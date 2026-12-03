// WeChatEye — 截取微信单个窗口并做本地 OCR，供 server.py 的 wechat_send_message 核对界面。
// 用法（经 `open` 启动，独立拥有屏幕录制权限）：
//   WeChatEye check [--request] --out result.json
//   WeChatEye ocr --window-id N --out result.json [--png shot.png]
// 坐标一律为全局屏幕点（左上角原点），与 CGEvent / System Events 一致。
// 截图做法借鉴 gist acmerfight/0a01249ef72970d07a2603dbb629e80f（MIT）：
// 微信窗口带 NSWindowSharingNone 时，直接截窗口是空白；先按 app 建流再 updateContentFilter 到窗口才有画面。
import Cocoa
import ScreenCaptureKit
import Vision
import CoreMedia
import CoreImage

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}
func write(_ obj: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    if let out = arg("--out") { try? data.write(to: URL(fileURLWithPath: out)) }
    else { FileHandle.standardOutput.write(data); print("") }
}
func fail(_ code: String, _ extra: [String: Any] = [:]) -> Never {
    var o: [String: Any] = ["ok": false, "error": code]; o.merge(extra) { a, _ in a }
    write(o); exit(1)
}

final class Grabber: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let lock = NSLock(); let ctx = CIContext()
    var frames: [CGImage] = []; var failure: Error?
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of t: SCStreamOutputType) {
        guard t == .screen, sb.isValid, let px = sb.imageBuffer else { return }
        let ci = CIImage(cvPixelBuffer: px)
        guard let img = ctx.createCGImage(ci, from: ci.extent) else { return }
        lock.lock(); frames.append(img); if frames.count > 4 { frames.removeFirst() }; lock.unlock()
    }
    func stream(_ s: SCStream, didStopWithError e: Error) { lock.lock(); failure = e; lock.unlock() }
    func latest() -> CGImage? { lock.lock(); defer { lock.unlock() }; return frames.last }
}

func isBlank(_ img: CGImage) -> Bool {
    let w = 64, h = 48
    var buf = [UInt8](repeating: 0, count: w * h)
    buf.withUnsafeMutableBytes { p in
        let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return Int(buf.max() ?? 0) - Int(buf.min() ?? 0) < 8
}

func scaleFor(_ display: SCDisplay) -> CGFloat {
    for s in NSScreen.screens {
        if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           n.uint32Value == display.displayID { return s.backingScaleFactor }
    }
    return 2
}

func capture(windowID: UInt32) async throws -> (CGImage, CGRect) {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    guard let win = content.windows.first(where: { $0.windowID == windowID }) else { fail("window_not_found") }
    guard let app = win.owningApplication else { fail("window_has_no_app") }
    let f = win.frame
    guard let display = content.displays.first(where: { $0.frame.intersects(f) && $0.frame.contains(CGPoint(x: f.midX, y: f.midY)) })
        ?? content.displays.first(where: { $0.frame.intersects(f) }) else { fail("display_not_found") }
    let scale = scaleFor(display)
    let cfg = SCStreamConfiguration()
    cfg.width = Int(f.width * scale); cfg.height = Int(f.height * scale)
    cfg.sourceRect = CGRect(x: f.minX - display.frame.minX, y: f.minY - display.frame.minY, width: f.width, height: f.height)
    cfg.showsCursor = false
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    cfg.queueDepth = 4
    let g = Grabber()
    let stream = SCStream(filter: SCContentFilter(display: display, including: [app], exceptingWindows: []),
                          configuration: cfg, delegate: g)
    try stream.addStreamOutput(g, type: .screen, sampleHandlerQueue: DispatchQueue(label: "eye.frames"))
    try await stream.startCapture()
    try await Task.sleep(for: .milliseconds(250))
    try await stream.updateContentFilter(SCContentFilter(display: display, including: [win]))
    try await Task.sleep(for: .milliseconds(450))
    var img: CGImage? = nil
    for _ in 0..<30 {
        if let i = g.latest(), !isBlank(i) { img = i; break }
        try await Task.sleep(for: .milliseconds(60))
    }
    try? await stream.stopCapture()
    guard let out = img else { fail("blank_capture", ["window": ["x": f.minX, "y": f.minY, "w": f.width, "h": f.height]]) }
    return (out, f)
}

func ocr(_ img: CGImage, frame f: CGRect) throws -> [[String: Any]] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: img).perform([req])
    return (req.results ?? []).compactMap { r in
        guard let c = r.topCandidates(1).first else { return nil }
        let b = r.boundingBox
        return ["text": c.string, "conf": Double(c.confidence),
                "x": Double(f.minX + b.minX * f.width), "y": Double(f.minY + (1 - b.maxY) * f.height),
                "w": Double(b.width * f.width), "h": Double(b.height * f.height)]
    }.sorted { (($0["y"] as! Double), ($0["x"] as! Double)) < (($1["y"] as! Double), ($1["x"] as! Double)) }
}

@main
struct WeChatEye {
    static func main() async {
        let cmd = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "check"
        if cmd == "check" {
            var ok = CGPreflightScreenCaptureAccess()
            if !ok && CommandLine.arguments.contains("--request") { ok = CGRequestScreenCaptureAccess() }
            write(["ok": true, "screen_capture": ok]); exit(0)
        }
        guard cmd == "ocr", let wid = arg("--window-id").flatMap({ UInt32($0) }) else { fail("usage") }
        guard CGPreflightScreenCaptureAccess() else { fail("screen_recording_permission_missing") }
        do {
            let t0 = Date()
            let (img, f) = try await capture(windowID: wid)
            if let png = arg("--png"), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: png) as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
            }
            let lines = try ocr(img, frame: f)
            write(["ok": true, "window": ["x": f.minX, "y": f.minY, "w": f.width, "h": f.height],
                   "image": ["w": img.width, "h": img.height], "lines": lines,
                   "ms": Int(Date().timeIntervalSince(t0) * 1000)])
            exit(0)
        } catch {
            fail("capture_error", ["detail": "\(error)"])
        }
    }
}
