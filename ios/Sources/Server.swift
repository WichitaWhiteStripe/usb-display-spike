import Foundation

/// 线协议：每条消息 = 1 字节类型 + 4 字节大端长度 + 负载。
/// 1 光标  负载：Float32 BE x、y（0~1 归一化）[+ vx、vy 速度] + UInt8 是否可见
/// 2 PING  负载原样回传（同类型），电脑端算往返延迟
/// 3 测速  负载丢弃，只计字节数
/// 4 视频  负载：一帧 H.264 Annex-B 数据
/// 5 统计  App → 电脑，负载 UTF-8 JSON，每秒一条
enum MsgType: UInt8 { case cursor = 1, ping = 2, bulk = 3, video = 4, stats = 5 }

protocol ServerDelegate: AnyObject {
    func serverStateChanged(_ text: String)
    func serverCursor(x: Float, y: Float, vx: Float, vy: Float, visible: Bool)
    func serverBulk(bytes: Int)
    func serverVideo(_ data: Data)
}

final class Server {
    static let port: UInt16 = 27100
    weak var delegate: ServerDelegate?
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private let writeLock = NSLock()

    func start() {
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    func send(type: MsgType, payload: Data) {
        writeLock.lock(); defer { writeLock.unlock() }
        guard clientFD >= 0 else { return }
        var header = Data([type.rawValue])
        var len = UInt32(payload.count).bigEndian
        header.append(Data(bytes: &len, count: 4))
        let packet = header + payload
        packet.withUnsafeBytes { raw in
            var off = 0
            while off < packet.count {
                let n = Darwin.send(clientFD, raw.baseAddress! + off, packet.count - off, 0)
                if n <= 0 { return }
                off += n
            }
        }
    }

    private func acceptLoop() {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        var yes: Int32 = 1
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Server.port.bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listenFD, 1) == 0 else {
            delegate?.serverStateChanged("监听端口 \(Server.port) 失败 errno=\(errno)")
            return
        }
        delegate?.serverStateChanged("等待电脑连接（端口 \(Server.port)）")
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { continue }
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            var nosig: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            writeLock.lock(); clientFD = fd; writeLock.unlock()
            delegate?.serverStateChanged("电脑已连接")
            readLoop(fd)
            writeLock.lock(); close(fd); clientFD = -1; writeLock.unlock()
            delegate?.serverStateChanged("连接断开，等待重连")
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        var off = 0
        let ok = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            while off < count {
                let n = recv(fd, raw.baseAddress! + off, count - off, 0)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
        return ok ? data : nil
    }

    private func readLoop(_ fd: Int32) {
        while true {
            guard let header = readExactly(fd, 5) else { return }
            let type = header[0]
            let len = Int(UInt32(header[1]) << 24 | UInt32(header[2]) << 16 | UInt32(header[3]) << 8 | UInt32(header[4]))
            guard len <= 16 * 1024 * 1024, let payload = len > 0 ? readExactly(fd, len) : Data() else { return }
            switch MsgType(rawValue: type) {
            case .cursor? where payload.count >= 9:
                // 负载：x y [vx vy]（Float32 大端，vx vy 单位是「屏宽/秒」，旧格式没有）+ 是否可见
                func f(_ i: Int) -> Float { Float(bitPattern: payload.dropFirst(i).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }) }
                let hasVel = payload.count >= 17
                delegate?.serverCursor(x: f(0), y: f(4), vx: hasVel ? f(8) : 0, vy: hasVel ? f(12) : 0,
                                       visible: payload[payload.startIndex + (hasVel ? 16 : 8)] != 0)
            case .ping?:
                send(type: .ping, payload: payload)
            case .bulk?:
                delegate?.serverBulk(bytes: len + 5)
            case .video?:
                delegate?.serverVideo(payload)
            default:
                break
            }
        }
    }
}
