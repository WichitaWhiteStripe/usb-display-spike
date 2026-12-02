"""第 1 期可行性验证：经苹果驱动的 usbmux 通道连到 iPad 上的测试 App。

用法（Windows 上的 Python）：
  python spike.py ping            往返延迟
  python spike.py bulk            USB 带宽
  python spike.py cursor [秒数]   把副屏上的鼠标坐标实时发给 iPad（定时查询）
  python spike.py cursor2 [秒数]  同上，改用鼠标钩子：一动就发，带速度，供 iPad 预测
  python spike.py video 文件.h264 [帧率] [--cursor]   播放测试视频（可同时发鼠标）
任何模式后面加 --wifi <iPad的IP>：不走 USB，直接经 Wi-Fi 连 iPad
"""
import ctypes
import ctypes.wintypes
import json
import plistlib
import socket
import statistics
import struct
import sys
import threading
import time

APP_PORT = 27100
T_CURSOR, T_PING, T_BULK, T_VIDEO, T_STATS = 1, 2, 3, 4, 5


# ---------- usbmux ----------
def _mux_request(sock, msg, tag):
    body = plistlib.dumps(msg)
    sock.sendall(struct.pack("<IIII", 16 + len(body), 1, 8, tag) + body)
    length, _ver, _type, _tag = struct.unpack("<IIII", _recv_exact(sock, 16))
    return plistlib.loads(_recv_exact(sock, length - 16))


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("连接被关闭")
        buf += chunk
    return buf


def connect_wifi(ip, port=APP_PORT):
    s = socket.create_connection((ip, port), timeout=5)
    s.settimeout(None)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    print(f"已经 Wi-Fi 连上 iPad {ip}:{port}")
    return s


def connect_ipad(port=APP_PORT):
    base = {"ClientVersionString": "usb-display-spike", "ProgName": "usb-display-spike"}
    s = socket.create_connection(("127.0.0.1", 27015))
    devices = _mux_request(s, {**base, "MessageType": "ListDevices"}, 1).get("DeviceList", [])
    s.close()
    usb = [d for d in devices if d["Properties"].get("ConnectionType") == "USB"]
    print(f"usbmux 设备数 {len(devices)}，USB 连接 {len(usb)}")
    if not usb:
        sys.exit("没找到 USB 连接的 iPad：检查线、是否点了「信任」、Apple Mobile Device Service 是否在运行")
    dev = usb[0]
    s = socket.create_connection(("127.0.0.1", 27015))
    r = _mux_request(s, {**base, "MessageType": "Connect", "DeviceID": dev["DeviceID"],
                         "PortNumber": socket.htons(port)}, 2)
    if r.get("Number") != 0:
        sys.exit(f"连不上 iPad 上的 App（usbmux 返回 {r.get('Number')}）：先在 iPad 上打开「USB副屏测试」")
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    print(f"已连上 iPad（DeviceID={dev['DeviceID']}）端口 {port}")
    return s


# ---------- 消息收发 ----------
class Link:
    def __init__(self, sock):
        self.sock = sock
        self.lock = threading.Lock()
        self.pongs = {}
        self.pong_event = threading.Event()
        self.stats = []
        threading.Thread(target=self._reader, daemon=True).start()

    def send(self, mtype, payload=b""):
        with self.lock:
            self.sock.sendall(struct.pack(">BI", mtype, len(payload)) + payload)

    def _reader(self):
        try:
            while True:
                mtype, length = struct.unpack(">BI", _recv_exact(self.sock, 5))
                payload = _recv_exact(self.sock, length) if length else b""
                if mtype == T_PING:
                    self.pongs[payload] = time.perf_counter()
                    self.pong_event.set()
                elif mtype == T_STATS:
                    st = json.loads(payload)
                    self.stats.append(st)
                    print("  iPad 统计:", st)
        except (ConnectionError, OSError):
            print("连接已断开")


# ---------- 鼠标坐标 ----------
class RECT(ctypes.Structure):
    _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long), ("right", ctypes.c_long), ("bottom", ctypes.c_long)]


class MONITORINFO(ctypes.Structure):
    _fields_ = [("cbSize", ctypes.c_ulong), ("rcMonitor", RECT), ("rcWork", RECT), ("dwFlags", ctypes.c_ulong)]


def secondary_monitor_rect():
    """取非主屏的矩形（物理像素）。iPad 副屏就是这块虚拟屏。"""
    ctypes.windll.shcore.SetProcessDpiAwareness(2)
    user32 = ctypes.windll.user32
    rects = []
    proc_t = ctypes.WINFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(RECT), ctypes.c_long)

    def cb(hmon, _hdc, _rc, _data):
        mi = MONITORINFO()
        mi.cbSize = ctypes.sizeof(MONITORINFO)
        user32.GetMonitorInfoW(ctypes.c_void_p(hmon), ctypes.byref(mi))
        r = mi.rcMonitor
        rects.append(((r.left, r.top, r.right, r.bottom), bool(mi.dwFlags & 1)))
        return 1

    user32.EnumDisplayMonitors(None, None, proc_t(cb), 0)
    print("显示器:", rects)
    others = [r for r, primary in rects if not primary]
    if not others:
        sys.exit("只有一块屏，找不到副屏")
    return others[0]


def cursor_loop(link, seconds, stop_event=None, hz=250):
    left, top, right, bottom = secondary_monitor_rect()
    pt = ctypes.wintypes.POINT()
    end = time.perf_counter() + seconds
    sent = 0
    last = None
    while time.perf_counter() < end and not (stop_event and stop_event.is_set()):
        ctypes.windll.user32.GetCursorPos(ctypes.byref(pt))
        inside = left <= pt.x < right and top <= pt.y < bottom
        x = (pt.x - left) / (right - left)
        y = (pt.y - top) / (bottom - top)
        cur = (round(x, 5), round(y, 5), inside)
        if cur != last:          # 坐标没变就不发，省带宽
            link.send(T_CURSOR, struct.pack(">ffB", x, y, 1 if inside else 0))
            sent += 1
            last = cur
        time.sleep(1 / hz)
    print(f"光标：{seconds} 秒内发出 {sent} 条")


class MSLLHOOKSTRUCT(ctypes.Structure):
    _fields_ = [("pt", ctypes.wintypes.POINT), ("mouseData", ctypes.c_ulong), ("flags", ctypes.c_ulong),
                ("time", ctypes.c_ulong), ("dwExtraInfo", ctypes.c_size_t)]


def cursor_hook_loop(link, seconds):
    """鼠标钩子：鼠标一动就发坐标+速度（屏宽/秒，指数平滑）；停下 20ms 补发一条速度 0。"""
    left, top, right, bottom = secondary_monitor_rect()
    w, h = right - left, bottom - top
    user32, kernel32 = ctypes.windll.user32, ctypes.windll.kernel32
    LRESULT = ctypes.c_ssize_t
    HOOKPROC = ctypes.WINFUNCTYPE(LRESULT, ctypes.c_int, ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM)
    user32.SetWindowsHookExW.restype = ctypes.c_void_p
    user32.SetWindowsHookExW.argtypes = [ctypes.c_int, HOOKPROC, ctypes.c_void_p, ctypes.c_ulong]
    user32.CallNextHookEx.restype = LRESULT
    user32.CallNextHookEx.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM]
    kernel32.GetModuleHandleW.restype = ctypes.c_void_p
    st = {"x": 0.5, "y": 0.5, "vx": 0.0, "vy": 0.0, "t": time.perf_counter(), "inside": False, "moving": False, "sent": 0}
    lk = threading.Lock()

    def send_state():
        link.send(T_CURSOR, struct.pack(">ffffB", st["x"], st["y"], st["vx"], st["vy"], 1 if st["inside"] else 0))
        st["sent"] += 1

    @HOOKPROC
    def proc(code, wparam, lparam):
        if code == 0 and wparam == 0x0200:  # WM_MOUSEMOVE
            m = ctypes.cast(lparam, ctypes.POINTER(MSLLHOOKSTRUCT)).contents
            now = time.perf_counter()
            with lk:
                x, y = (m.pt.x - left) / w, (m.pt.y - top) / h
                dt = max(now - st["t"], 0.001)
                a = 0.5  # 平滑系数：越大越跟新值
                st["vx"] = a * (x - st["x"]) / dt + (1 - a) * st["vx"]
                st["vy"] = a * (y - st["y"]) / dt + (1 - a) * st["vy"]
                st.update(x=x, y=y, t=now, inside=left <= m.pt.x < right and top <= m.pt.y < bottom, moving=True)
                send_state()
        return user32.CallNextHookEx(None, code, wparam, lparam)

    def idle_watch():
        end = time.perf_counter() + seconds
        while time.perf_counter() < end:
            time.sleep(0.005)
            with lk:
                if st["moving"] and time.perf_counter() - st["t"] > 0.02:
                    st.update(vx=0.0, vy=0.0, moving=False)
                    send_state()
        user32.PostThreadMessageW(main_tid, 0x0012, 0, 0)  # WM_QUIT

    main_tid = kernel32.GetCurrentThreadId()
    hook = user32.SetWindowsHookExW(14, proc, kernel32.GetModuleHandleW(None), 0)  # WH_MOUSE_LL
    if not hook:
        sys.exit("装鼠标钩子失败")
    threading.Thread(target=idle_watch, daemon=True).start()
    msg = ctypes.wintypes.MSG()
    while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
        pass
    user32.UnhookWindowsHookEx(ctypes.c_void_p(hook))
    print(f"鼠标钩子：{seconds} 秒内发出 {st['sent']} 条")


# ---------- 测试项 ----------
def test_ping(link, count=300):
    rtts = []
    for i in range(count):
        token = struct.pack(">Q", i) + b"x" * 56
        link.pong_event.clear()
        t0 = time.perf_counter()
        link.send(T_PING, token)
        while token not in link.pongs:
            if not link.pong_event.wait(1):
                break
            link.pong_event.clear()
        if token in link.pongs:
            rtts.append((link.pongs.pop(token) - t0) * 1000)
        time.sleep(0.01)
    rtts.sort()
    print(f"往返延迟（{len(rtts)}/{count} 条有回应）：最小 {rtts[0]:.2f} ms，中位 {statistics.median(rtts):.2f} ms，"
          f"95% {rtts[int(len(rtts) * 0.95) - 1]:.2f} ms，最大 {rtts[-1]:.2f} ms")


def test_bulk(link, seconds=6, chunk=256 * 1024):
    payload = b"\0" * chunk
    t0 = time.perf_counter()
    sent = 0
    while time.perf_counter() - t0 < seconds:
        link.send(T_BULK, payload)
        sent += chunk
    dt = time.perf_counter() - t0
    print(f"电脑端发送：{sent / dt / 1048576:.2f} MB/s（{sent / 1048576:.0f} MB / {dt:.1f} 秒）")
    time.sleep(2)


def split_access_units(data):
    """按起始码切 NAL，再按「第一个片的 first_mb_in_slice==0」切成帧。"""
    idx, i, n = [], 0, len(data)
    while i + 3 < n:
        if data[i] == 0 and data[i + 1] == 0 and (data[i + 2] == 1 or (data[i + 2] == 0 and data[i + 3] == 1)):
            idx.append(i)
            i += 3 if data[i + 2] == 1 else 4
        else:
            i += 1
    nals = [data[a:(idx[k + 1] if k + 1 < len(idx) else n)] for k, a in enumerate(idx)]
    units, cur, has_slice = [], b"", False
    for nal in nals:
        h = 3 if nal[2] == 1 else 4
        t = nal[h] & 0x1F
        starts_new = (t in (7, 9)) or (t in (1, 5) and nal[h + 1] & 0x80)
        if starts_new and has_slice:
            units.append(cur)
            cur, has_slice = b"", False
        cur += nal
        has_slice = has_slice or t in (1, 5)
    if cur:
        units.append(cur)
    return units


def test_video(link, path, fps, with_cursor):
    units = split_access_units(open(path, "rb").read())
    print(f"{path}：{len(units)} 帧，按 {fps} 帧/秒发送，平均每帧 {sum(map(len, units)) / len(units) / 1024:.1f} KB")
    stop = threading.Event()
    if with_cursor:
        threading.Thread(target=cursor_loop, args=(link, 3600, stop), daemon=True).start()
    t0 = time.perf_counter()
    late = 0
    for k, au in enumerate(units):
        due = t0 + k / fps
        now = time.perf_counter()
        if now < due:
            time.sleep(due - now)
        elif now - due > 1 / fps:
            late += 1
        link.send(T_VIDEO, au)
    dt = time.perf_counter() - t0
    stop.set()
    print(f"发完 {len(units)} 帧，用时 {dt:.1f} 秒（实际 {len(units) / dt:.1f} 帧/秒，落后超过一帧的 {late} 次）")
    time.sleep(2)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    mode = sys.argv[1]
    if mode == "devices":
        s = socket.create_connection(("127.0.0.1", 27015))
        r = _mux_request(s, {"MessageType": "ListDevices", "ClientVersionString": "x", "ProgName": "x"}, 1)
        for d in r.get("DeviceList", []):
            p = d["Properties"]
            print(d["DeviceID"], p.get("ConnectionType"), p.get("SerialNumber"))
        return
    if "--wifi" in sys.argv:
        k = sys.argv.index("--wifi")
        ip = sys.argv[k + 1]
        del sys.argv[k:k + 2]
        link = Link(connect_wifi(ip))
    else:
        link = Link(connect_ipad())
    time.sleep(0.3)
    if mode == "ping":
        test_ping(link)
    elif mode == "bulk":
        test_bulk(link)
    elif mode == "cursor":
        cursor_loop(link, float(sys.argv[2]) if len(sys.argv) > 2 else 30)
    elif mode == "cursor2":
        cursor_hook_loop(link, float(sys.argv[2]) if len(sys.argv) > 2 else 60)
    elif mode == "video":
        fps = float(sys.argv[3]) if len(sys.argv) > 3 and not sys.argv[3].startswith("--") else 60
        test_video(link, sys.argv[2], fps, "--cursor" in sys.argv)
    else:
        sys.exit(__doc__)
    if link.stats:
        print("最后一条 iPad 统计:", link.stats[-1])


if __name__ == "__main__":
    main()
