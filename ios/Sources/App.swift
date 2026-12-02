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
    private var cursor = (x: Float(0.5), y: Float(0.5), visible: false)
    private var state = "启动中"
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
    }

    /// 每次屏幕刷新都把圆点放到最新坐标：坐标来多快，圆点就跟多快，不等视频帧
    @objc private func tick() {
        ticks += 1
        lock.lock(); let c = cursor; let s = state; lock.unlock()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dot.isHidden = !c.visible
        dot.position = CGPoint(x: CGFloat(c.x) * view.bounds.width, y: CGFloat(c.y) * view.bounds.height)
        CATransaction.commit()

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
    func serverCursor(x: Float, y: Float, visible: Bool) {
        lock.lock(); cursor = (x, y, visible); cursorMsgs += 1; lock.unlock()
    }
    func serverBulk(bytes: Int) { lock.lock(); bulkBytes += bytes; lock.unlock() }
    func serverVideo(_ data: Data) { decoder.decode(accessUnit: data) }
}
