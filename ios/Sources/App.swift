import UIKit
import AVFoundation

@UIApplicationMain
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        application.isIdleTimerDisabled = true
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = ViewController()
        window?.makeKeyAndVisible()
        return true
    }
}

final class ViewController: UIViewController, ServerDelegate {
    private let server = Server()
    private let decoder = VideoDecoder()
    private let videoLayer = AVSampleBufferDisplayLayer()
    private let dot = CALayer()
    private let hud = UILabel()
    private let lock = NSLock()
    private var cursor = (x: Float(0.5), y: Float(0.5), vx: Float(0), vy: Float(0), visible: false, at: CACurrentMediaTime())
    private var state = "启动中"
    /// 点屏幕切换：0 原始（等刷新再画） 1 收到就画 2 收到就画+预测16ms 3 收到就画+预测33ms
    private var mode = 0
    private let modeNames = ["模式 0：原始（等刷新再画）", "模式 1：收到就画", "模式 2：收到就画 + 预测 16ms", "模式 3：收到就画 + 预测 33ms"]
    private let modeLeads = [0.0, 0.0, 0.016, 0.033]
    private let modeLabel = UILabel()
    private var cursorMsgs = 0, bulkBytes = 0, ticks = 0
    private var lastStats = CACurrentMediaTime()

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        videoLayer.videoGravity = .resizeAspect
        view.layer.addSublayer(videoLayer)
        dot.bounds = CGRect(x: 0, y: 0, width: 22, height: 22)
        dot.cornerRadius = 11
        dot.backgroundColor = UIColor.systemRed.cgColor
        dot.borderColor = UIColor.white.cgColor
        dot.borderWidth = 2
        view.layer.addSublayer(dot)
        hud.numberOfLines = 0
        hud.font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        hud.textColor = .white
        hud.backgroundColor = UIColor(white: 0, alpha: 0.55)
        view.addSubview(hud)
        modeLabel.font = UIFont.boldSystemFont(ofSize: 30)
        modeLabel.textColor = .yellow
        modeLabel.textAlignment = .center
        modeLabel.backgroundColor = UIColor(white: 0, alpha: 0.55)
        modeLabel.text = modeNames[mode] + "（点屏幕切换）"
        view.addSubview(modeLabel)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(nextMode)))

        decoder.onFrame = { [weak self] image in self?.enqueue(image) }
        server.delegate = self
        server.start()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        videoLayer.frame = view.bounds
        hud.frame = CGRect(x: 12, y: 12, width: 460, height: 190)
        modeLabel.frame = CGRect(x: 0, y: view.bounds.height - 70, width: view.bounds.width, height: 56)
    }

    @objc private func nextMode() {
        mode = (mode + 1) % modeNames.count
        modeLabel.text = modeNames[mode] + "（点屏幕切换）"
    }

    /// 算红点该画在哪：带预测的模式按速度往前推（收到坐标后过去的时间 + 预测量）；
    /// 坐标 40ms 没更新就当鼠标停了，不再外推，免得冲过头。
    private func placeDot() {
        lock.lock(); let c = cursor; lock.unlock()
        var x = c.x, y = c.y
        let lead = modeLeads[mode]
        if lead > 0 {
            let age = CACurrentMediaTime() - c.at
            if age < 0.04 {
                let ahead = Float(age + lead)
                x = min(max(x + c.vx * ahead, 0), 1)
                y = min(max(y + c.vy * ahead, 0), 1)
            }
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dot.isHidden = !c.visible
        dot.position = CGPoint(x: CGFloat(x) * view.bounds.width, y: CGFloat(y) * view.bounds.height)
        CATransaction.commit()
    }

    /// 每次屏幕刷新都重新放一次红点（模式 0 只靠这里；带预测的模式靠这里持续外推）
    @objc private func tick() {
        ticks += 1
        lock.lock(); let s = state; lock.unlock()
        placeDot()

        let now = CACurrentMediaTime()
        guard now - lastStats >= 1 else { return }
        let dt = now - lastStats; lastStats = now
        lock.lock()
        let cps = Double(cursorMsgs) / dt, mbps = Double(bulkBytes) / dt / 1_048_576
        cursorMsgs = 0; bulkBytes = 0
        lock.unlock()
        let fps = Double(decoder.decodedFrames) / dt
        let avg = decoder.decodedFrames > 0 ? decoder.decodeMsTotal / Double(decoder.decodedFrames) : 0
        let mx = decoder.decodeMsMax, errs = decoder.decodeErrors
        decoder.resetStats()
        let screenFps = Double(ticks) / dt; ticks = 0
        hud.text = String(format: " %@\n 屏幕刷新 %.0f 次/秒\n 收到光标 %.0f 次/秒\n 测速 %.2f MB/s\n 解码 %.1f 帧/秒  平均 %.1f ms  最长 %.1f ms\n 解码错误 %d",
                          s, screenFps, cps, mbps, fps, avg, mx, errs)
        let json = String(format: "{\"screen_fps\":%.1f,\"cursor_per_s\":%.1f,\"bulk_MBps\":%.3f,\"decode_fps\":%.1f,\"decode_ms_avg\":%.2f,\"decode_ms_max\":%.2f,\"decode_errors\":%d}",
                          screenFps, cps, mbps, fps, avg, mx, errs)
        server.send(type: .stats, payload: Data(json.utf8))
    }

    private func enqueue(_ image: CVImageBuffer) {
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &fmt)
        guard let f = fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: f,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sb = sample else { return }
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        DispatchQueue.main.async {
            if self.videoLayer.status == .failed { self.videoLayer.flush() }
            self.videoLayer.enqueue(sb)
        }
    }

    // MARK: ServerDelegate（在网络线程上被调用）
    func serverStateChanged(_ text: String) { lock.lock(); state = text; lock.unlock() }
    func serverCursor(x: Float, y: Float, vx: Float, vy: Float, visible: Bool) {
        lock.lock(); cursor = (x, y, vx, vy, visible, CACurrentMediaTime()); cursorMsgs += 1; lock.unlock()
        // 模式 1~3：收到就立刻更新，不等下一次刷新
        DispatchQueue.main.async { if self.mode > 0 { self.placeDot() } }
    }
    func serverBulk(bytes: Int) { lock.lock(); bulkBytes += bytes; lock.unlock() }
    func serverVideo(_ data: Data) { decoder.decode(accessUnit: data) }
}
