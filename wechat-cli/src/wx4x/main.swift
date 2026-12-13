// wechat-cli4x — WeChat 4.x (中文 UI) driver via screenshot + OCR + CGEvent.
// Adapted from OliviaY1/wechat-cli for WeChat 4.2.x with limited accessibility support.
// Usage:
//   wechat-cli4x mcp (standalone Mac stdio)
//   wechat-cli4x status
//   wechat-cli4x chats
//   wechat-cli4x read [--chat <name>] [--limit N]
//   wechat-cli4x send-request  (JSON on stdin, defaults to dry run)
// All output is JSON on stdout; diagnostics on stderr.

import AppKit
import CoreGraphics
import Foundation
import Vision

// MARK: - small utils

func wait(_ ms: Int) { usleep(useconds_t(ms * 1000)) }
func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

func json(_ obj: [String: Any]) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
          let s = String(data: d, encoding: .utf8) else { return "{}" }
    return s
}
func out(_ obj: [String: Any]) { print(json(obj)) }

struct Line {
    let text: String
    let x: Double, y: Double, w: Double, h: Double  // normalized, origin bottom-left
    var centerNY: Double { y + h / 2 }
}

// MARK: - layout constants
// 全部为窗口内归一化坐标（0-1，相对窗口宽高；y 为 bottom-origin，nyTop = 1 - y）。
// 标定基准：WeChat 4.2.1 中文 UI、窗口 858x660。换机器/换微信版本后如行为异常，
// 先跑 `wechat-cli4x calibrate` 导出布局数据，再对照调整本结构体（只改这一处）。
struct L {
    struct Point { let x: Double; let yTop: Double }  // yTop = 距窗口顶部比例
    static let searchBox = Point(x: 0.17, yTop: 0.045)      // 左上「搜索」框点击点
    static let inputBox = Point(x: 0.60, yTop: 0.84)        // 聊天文本输入框（在底部图标条上方）
    static let searchZoneX: ClosedRange<Double> = 0.05...0.30   // 搜索框 OCR 区
    static let searchZoneY: ClosedRange<Double> = 0.88...1.00   // (bottom-origin)
    static let listZoneX: ClosedRange<Double> = 0.07...0.36     // 左聊天列表区
    static let listZoneY: ClosedRange<Double> = 0.03...0.93
    static let timeMinX = 0.29                                  // 列表时间戳最小 x（时间行锚点）
    static let headerZoneX: ClosedRange<Double> = 0.36...0.80   // 右面板标题区
    static let headerZoneY: ClosedRange<Double> = 0.90...1.00
    static let msgZoneX: ClosedRange<Double> = 0.36...0.98      // 右消息区
    static let echoZoneY: ClosedRange<Double> = 0.22...0.93     // 回显验证区
    static let inputZoneY: ClosedRange<Double> = 0.10...0.22    // 输入框残留区（bottom-origin）
    static let readZoneY: ClosedRange<Double> = 0.06...0.92     // read 消息行区
}

// MARK: - WeChat app + window

func wechatApp() -> NSRunningApplication? {
    NSWorkspace.shared.runningApplications.first {
        $0.bundleIdentifier == "com.tencent.xinWeChat"
            && ($0.executableURL?.lastPathComponent == "WeChat")
    }
}

struct Win {
    let id: CGWindowID
    let bounds: CGRect  // global screen points, origin top-left
    let sharingDisabled: Bool
}

func wechatWindows() -> [Win] {
    guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
    var wins: [Win] = []
    for info in infos {
        guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "com.tencent.xinWeChat",
              app.executableURL?.lastPathComponent == "WeChat",
              let num = info[kCGWindowNumber as String] as? CGWindowID,
              let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
              let b = info[kCGWindowBounds as String] as? [String: CGFloat],
              let X = b["X"], let Y = b["Y"], let W = b["Width"], let H = b["Height"],
              W > 300, H > 300
        else { continue }
        wins.append(Win(id: num, bounds: CGRect(x: X, y: Y, width: W, height: H),
                        sharingDisabled: (info[kCGWindowSharingState as String] as? Int) == 0))
    }
    return wins.sorted { $0.bounds.width * $0.bounds.height > $1.bounds.width * $1.bounds.height }
}

// MARK: - screenshot + OCR

func captureError(_ win: Win) -> String {
    if !CGPreflightScreenCaptureAccess() { return "screen_permission_missing" }
    return win.sharingDisabled ? "window_capture_blocked" : "screenshot_failed"
}

func screenshot(_ win: Win) -> CGImage? {
    // Don't launch a screen capture or OCR for a non-shareable WeChat window.
    guard !win.sharingDisabled, CGPreflightScreenCaptureAccess() else { return nil }
    // A failed or concurrent capture must never return another chat's screenshot.
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("wechat4x-" + UUID().uuidString)
    do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
    } catch { return nil }
    defer { try? fm.removeItem(at: dir) }
    let path = dir.appendingPathComponent("window.png").path
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-l", String(win.id), "-x", "-o", path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    guard p.terminationStatus == 0,
          let img = NSImage(contentsOfFile: path),
          let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.cgImage
}

func ocr(_ cg: CGImage) -> [Line] {
    var lines: [Line] = []
    let req = VNRecognizeTextRequest { r, _ in
        guard let obs = r.results as? [VNRecognizedTextObservation] else { return }
        for o in obs {
            guard let c = o.topCandidates(1).first else { continue }
            let b = o.boundingBox
            let t = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { lines.append(Line(text: t, x: b.origin.x, y: b.origin.y, w: b.size.width, h: b.size.height)) }
        }
    }
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    return lines
}

// MARK: - input helpers

func screenPoint(_ win: Win, nx: Double, nyTop: Double) -> CGPoint {
    // nyTop: normalized from window TOP (0..1)
    CGPoint(x: win.bounds.origin.x + nx * win.bounds.width,
            y: win.bounds.origin.y + nyTop * win.bounds.height)
}
final class Clip {
    private let pb: NSPasteboard
    private var saved: [NSPasteboardItem] = []
    init(_ board: NSPasteboard = .general) { pb = board }
    func save() throws {
        let items = pb.pasteboardItems ?? []
        guard !items.isEmpty || (pb.types ?? []).isEmpty else { throw UIProblem("clipboard_unavailable") }
        saved = try items.map { item in
            let ni = NSPasteboardItem()
            for t in item.types {
                guard let data = item.data(forType: t), ni.setData(data, forType:t)
                else { throw UIProblem("clipboard_unavailable") }
            }
            return ni
        }
    }
    func set(_ s: String) {
        let item = NSPasteboardItem()
        item.setString(s, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        pb.writeObjects([item])
    }
    func restore() {
        pb.clearContents()
        if !saved.isEmpty { pb.writeObjects(saved) }
    }
}

// MARK: - UI region logic (layout of WeChat 4.2.x 中文 UI)

// search box visible → logged in, on Chats tab
func hasSearchBox(_ lines: [Line]) -> Bool {
    lines.contains { $0.text.contains("搜索") && $0.x < 0.40 && $0.y > 0.90 }
}
// right panel header (open chat title), y near top
func headerText(_ lines: [Line]) -> String {
    lines.filter { L.headerZoneX.contains($0.x) && L.headerZoneY.contains($0.y) }
        .sorted { $0.x < $1.x }
        .map(\.text)
        .joined(separator: " ")
}
// chat list rows (left panel): time lines (x>=0.29) anchor each row;
// name = x<0.29 line nearest the anchor; preview = lines below name until next row.
func listRows(_ lines: [Line]) -> [[String: String]] {
    let ls = lines.filter { L.listZoneX.contains($0.x) && L.listZoneY.contains($0.y) }
    let anchors = ls.filter { $0.x >= L.timeMinX }.sorted { $0.y > $1.y }
    var claimed = Set<Int>()
    var entries: [(y: Double, name: String, preview: String)] = []
    for (i, a) in anchors.enumerated() {
        let nextY = i + 1 < anchors.count ? anchors[i + 1].centerNY : -1
        var bestIdx = -1, bestD = 1e9
        for (j, l) in ls.enumerated() where l.x < 0.29 {
            let c = l.centerNY
            guard c >= a.centerNY - 0.028, c <= a.centerNY + 0.022 else { continue }
            let d = abs(c - a.centerNY)
            if d < bestD { bestIdx = j; bestD = d }
        }
        guard bestIdx >= 0 else { continue }
        claimed.insert(bestIdx)
        let name = ls[bestIdx].text
        let nameC = ls[bestIdx].centerNY
        var preview: [String] = []
        for (j, l) in ls.enumerated() where l.x < 0.29 && !claimed.contains(j) {
            let c = l.centerNY
            if c < nameC - 0.015, c > a.centerNY - 0.066, (nextY < 0 || c > nextY + 0.02) {
                preview.append(l.text); claimed.insert(j)
            }
        }
        entries.append((y: a.centerNY, name: name,
                        preview: preview.sorted { $0 > $1 }.joined(separator: " ")))
    }
    // name-only rows (no time): remaining unclaimed x<0.29 lines, cluster by gap
    let rest = ls.enumerated().filter { $0.element.x < 0.29 && !claimed.contains($0.offset) }
        .sorted { $0.element.y > $1.element.y }
    var cluster: [Line] = []
    var lastY: Double? = nil
    func flush() {
        if let top = cluster.max(by: { $0.y < $1.y }) {
            let name = top.text
            if name != "折叠置顶聊天" && !name.hasPrefix("折叠置顶") {
                let prev = cluster.filter { $0.y < top.y - 0.01 }
                    .sorted { $0.y > $1.y }.map(\.text).joined(separator: " ")
                entries.append((y: top.centerNY, name: name, preview: prev))
            }
        }
        cluster = []
    }
    for (_, l) in rest {
        if let ly = lastY, ly - l.centerNY > 0.05 { flush() }
        cluster.append(l); lastY = l.centerNY
    }
    flush()
    entries.sort { $0.y > $1.y }
    return entries.map { ["name": $0.name, "preview": $0.preview] }
}

// input box region: bottom-origin y in [0.10, 0.22]
func inputAreaText(_ lines: [Line]) -> String {
    lines.filter { L.msgZoneX.contains($0.x) && L.inputZoneY.contains($0.y) }
        .sorted { $0.y > $1.y }
        .map(\.text)
        .joined(separator: " ")
}

// MARK: - commands

func cmdStatus() {
    guard wechatApp() != nil else {
        out(["state": "wechat_not_running", "wechat_running": false]); return
    }
    guard let win = wechatWindows().first else {
        out(["state": "no_window", "wechat_running": true]); return
    }
    let state: String
    if let cg = screenshot(win) {
        let lines = ocr(cg)
        if lines.isEmpty {
            state = win.sharingDisabled ? captureError(win) : "no_visible_text"
        } else {
            state = hasSearchBox(lines) ? "ready" : "logged_out_or_not_on_chats_tab"
        }
    } else {
        state = captureError(win)
    }
    out(["state": state, "wechat_running": true, "keyboard_send": AXIsProcessTrusted(),
         "window": ["x": win.bounds.origin.x, "y": win.bounds.origin.y,
                    "width": win.bounds.width, "height": win.bounds.height]])
}

func cmdChats() {
    guard wechatApp() != nil else { out(["error": "wechat_not_running"]); return }
    guard let win = wechatWindows().first else { out(["error": "no_window"]); return }
    guard let cg = screenshot(win) else { out(["error": captureError(win)]); return }
    let lines = ocr(cg)
    guard !lines.isEmpty else { out(["error": win.sharingDisabled ? captureError(win) : "no_visible_text"]); return }
    guard hasSearchBox(lines) else { out(["error": "logged_out_or_not_on_chats_tab"]); return }
    var chats: [[String: String]] = []
    for row in listRows(lines) {
        chats.append(row)
    }
    out(["chats": chats])
}

func cmdRead(chat: String?, limit: Int) {
    guard wechatApp() != nil else { out(["error": "wechat_not_running"]); return }
    guard let win = wechatWindows().first else { out(["error": "no_window"]); return }
    let focus = HistoryFocus()
    defer { focus.restore() }
    if let c = chat, let app = wechatApp() {
        do { try ensureChat(app, win, c, focus:focus) }
        catch let err as UIProblem { out(["error": err.code]); return }
        catch { out(["error": "open_exact_chat"]); return }
    }
    // Read the title and messages from the same frame, even if the user switches chats.
    guard let cg = screenshot(win) else { out(["error": captureError(win)]); return }
    let lines = ocr(cg)
    guard !lines.isEmpty else {
        out(["error": win.sharingDisabled ? captureError(win) : "no_visible_text"]); return
    }
    let header = headerText(lines)
    guard !header.isEmpty else { out(["error": "no_open_chat"]); return }
    if let c = chat, strictText(header) != strictText(c) {
        out(["error": "header_verify_failed"]); return
    }
    out(["chat": chat ?? header, "messages": Array(visibleMessages(lines).suffix(max(1, limit)))])
}

func visibleMessages(_ lines: [Line]) -> [[String: String]] {
    let ls = lines.filter {
        L.msgZoneX.contains($0.x) && $0.y > L.inputZoneY.upperBound && $0.y < L.headerZoneY.lowerBound
    }
        .sorted { $0.y > $1.y }
    // Vision coordinates increase upwards. Keep the bottom rows and return them in reading order.
    var rows: [[Line]] = []
    var cur: [Line] = []
    var lastY: Double? = nil
    for l in ls {
        if let ly = lastY, ly - l.centerNY > 0.03 { rows.append(cur); cur = [] }
        cur.append(l); lastY = l.centerNY
    }
    if !cur.isEmpty { rows.append(cur) }
    var msgs: [[String: String]] = []
    for row in rows {
        let s = row.sorted { $0.x < $1.x }
        guard let first = s.first else { continue }
        if s.count > 1, first.text.hasSuffix("：") || first.text.hasSuffix(":") {
            msgs.append(["sender": String(first.text.dropLast()),
                         "text": s.dropFirst().map(\.text).joined(separator: " ")])
        } else {
            msgs.append(["text": s.map(\.text).joined(separator: " ")])
        }
    }
    return msgs
}

// MARK: - Portable UI commands. Inputs come over stdin and only the chosen chat is read.

typealias Reply = [String: Any]
struct UIProblem: Error {
    let code: String
    init(_ code: String) { self.code = code }
}

func strictText(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
}

func checkedFrame(_ win: Win, chat: String) throws -> [Line] {
    guard let current = wechatWindows().first, current.id == win.id,
          current.bounds == win.bounds else { throw UIProblem("window_changed") }
    guard let cg = screenshot(win) else { throw UIProblem(captureError(win)) }
    let lines = ocr(cg)
    guard !lines.isEmpty else { throw UIProblem(win.sharingDisabled ? captureError(win) : "no_visible_text") }
    guard hasSearchBox(lines) else { throw UIProblem("logged_out_or_not_on_chats_tab") }
    guard strictText(headerText(lines)) == strictText(chat) else { throw UIProblem("open_exact_chat") }
    return lines
}

func requireFront(_ app: NSRunningApplication, _ win: Win, at point: CGPoint? = nil) throws {
    let point = point ?? CGPoint(x: win.bounds.midX, y: win.bounds.midY)
    guard app.isActive, let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                                kCGNullWindowID) as? [[String: Any]],
          let front = windows.first(where: { info in
              guard (info[kCGWindowLayer as String] as? Int) == 0,
                    (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                    let b = info[kCGWindowBounds as String] as? [String:CGFloat],
                    let x=b["X"], let y=b["Y"], let w=b["Width"], let h=b["Height"]
              else { return false }
              return CGRect(x:x, y:y, width:w, height:h).contains(point)
          }),
          (front[kCGWindowNumber as String] as? CGWindowID) == win.id else {
        throw UIProblem("wechat_not_frontmost")
    }
}

func bringFront(_ app: NSRunningApplication) throws {
    if app.isActive { return }
    if #available(macOS 14.0, *) { NSApplication.shared.yieldActivation(to: app) }
    guard let url = app.bundleURL else { throw UIProblem("wechat_not_frontmost") }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.createsNewApplicationInstance = false
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    let deadline = Date(timeIntervalSinceNow: 1.5)
    while !app.isActive && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
    guard app.isActive else { throw UIProblem("wechat_not_frontmost") }
}

func targetKey(_ app: NSRunningApplication, _ win: Win, _ code: CGKeyCode, _ flags: CGEventFlags = []) throws {
    try requireFront(app, win)
    try processKey(app, code, flags)
}

func targetClick(_ app: NSRunningApplication, _ win: Win, _ point: CGPoint) throws {
    try requireFront(app, win, at: point)
    guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point,
                             mouseButton: .left), let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                             mouseCursorPosition: point, mouseButton: .left) else { throw UIProblem("event_unavailable") }
    // Used only when selecting a visible history row. Never move the system cursor.
    down.postToPid(app.processIdentifier)
    wait(45)
    up.postToPid(app.processIdentifier)
}

// Passive reads must not activate any application. If a chat selection or
// a page scroll requires focus, take it at most once and return it on exit.
final class HistoryFocus {
    private var previous: NSRunningApplication?
    private var current: NSRunningApplication?
    private var stamp: [UInt32]?

    func activate(_ app: NSRunningApplication) throws {
        if stamp == nil {
            stamp = try idleInput()
            previous = NSWorkspace.shared.frontmostApplication
            current = app
            try bringFront(app)
        }
        try verify()
    }

    func verify() throws {
        if let stamp = stamp {
            guard hardwareInput() == stamp, current?.isActive == true else { throw UIProblem("user_input_detected") }
        }
    }

    func restore() {
        if let current = current, let stamp = stamp, hardwareInput() == stamp {
            restoreFront(previous,from:current)
        }
    }
}

// Use a unique, visible conversation row only. Never press Return in global search.
func ensureChat(_ app: NSRunningApplication, _ win: Win, _ chat: String, focus: HistoryFocus) throws {
    do { _ = try checkedFrame(win, chat: chat); return }
    catch let problem as UIProblem {
        if problem.code != "open_exact_chat" { throw problem }
    }
    guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
    try focus.activate(app)
    guard let fresh = wechatWindows().first, fresh.id == win.id, fresh.bounds == win.bounds,
          let cg = screenshot(win) else { throw UIProblem("window_changed") }
    let lines = ocr(cg)
    let target = strictText(chat)
    guard hasSearchBox(lines), listRows(lines).filter({ strictText($0["name"] ?? "") == target }).count == 1
    else { throw UIProblem("open_exact_chat") }
    let matching = lines.filter { L.listZoneX.contains($0.x) && $0.x < L.timeMinX &&
        L.listZoneY.contains($0.y) && strictText($0.text) == target }
    guard matching.count == 1, let row = matching.first else { throw UIProblem("open_exact_chat") }
    try focus.verify()
    try targetClick(app, win, screenPoint(win, nx: row.x + row.w / 2, nyTop: 1 - row.centerNY))
    wait(450)
    _ = try checkedFrame(win, chat: chat)
}

// An overlap between two viewports is not a second message. Keep repetitions within a viewport.
func newRows(_ older: [[String:String]], before newer: [[String:String]]) -> [[String:String]] {
    var overlap = min(older.count, newer.count)
    while overlap > 0 && !older.suffix(overlap).elementsEqual(newer.prefix(overlap)) { overlap -= 1 }
    return Array(older.dropLast(overlap))
}

func scanHistory(_ pages: Int, _ limit: Int, _ query: String,
                 frame: () throws -> [Line], earlier: () throws -> Void) throws -> Reply {
    var messages: [[String:String]] = [], previous: [[String:String]] = []
    var visited = 0, stop = "page_limit"
    for p in 0..<pages {
        do {
            if p > 0 { try earlier() }
            var current = visibleMessages(try frame())
            if p > 0 && current == previous { wait(400); current = visibleMessages(try frame()) }
            if p > 0 && current == previous { stop = "no_further_movement"; break }
            let fresh = p == 0 ? current : newRows(current, before: previous)
            visited += 1
            previous = current
            let hits = fresh.filter { query.isEmpty || ($0["text"] ?? "").localizedCaseInsensitiveContains(query) }
            messages = hits + messages
            if messages.count >= limit { stop = "result_limit"; break }
        } catch let error as UIProblem {
            if visited == 0 { throw error }
            stop = error.code
            break
        }
    }
    return ["source": "ui", "pages_read": visited, "stop_reason": stop,
            "coverage": "scanned_viewports_only", "messages": Array(messages.suffix(limit))]
}

// A standalone Mac has no authoritative live session index. When the main
// window is protected, let its owner verify the first row before detaching.
// Closing or timing out never approves an action. A text request always shows
// both the exact title and the complete message in a local confirmation.
func approvePortable(_ chat: String, text: String?, checkRow: Bool,
                     returnTo: NSRunningApplication? = nil, file: Bool = false) -> Bool {
    let host = NSApplication.shared
    let previous = returnTo ?? NSWorkspace.shared.frontmostApplication
    host.setActivationPolicy(.accessory)
    host.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = text == nil ? "打开「" + chat + "」的独立窗口？" : "给「" + chat + "」发一条微信消息？"
    if file { alert.messageText = "给「" + chat + "」发送这个文件？" }
    let question = checkRow ? "请看微信左侧会话列表，确认第一行的头像和完整标题是目标。若有同名、位置变化或看不清，请取消。\n" : ""
    alert.informativeText = question + (text == nil ? "本次只打开窗口，不输入消息。" : "请核对收件人、全文和输入框。若有同名联系人、旧草稿或附件，请取消。")
    if file { alert.informativeText = question + "请核对收件人、文件路径、大小和内容。若有同名、草稿或附件，请取消。" }
    if let text = text {
        let scroller = NSScrollView(frame: NSRect(x: 0, y: 0, width: 390, height: 130))
        let view = NSTextView(frame: scroller.bounds)
        view.isEditable = false
        view.isRichText = false
        view.string = text
        view.autoresizingMask = [.width]
        scroller.hasVerticalScroller = true
        scroller.documentView = view
        alert.accessoryView = scroller
    }
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: text == nil ? "确认并打开" : "确认并发送").keyEquivalent = ""
    let timer = Timer(timeInterval: 35, repeats: false) { _ in NSApp.abortModal() }
    RunLoop.main.add(timer, forMode: .common)
    defer {
        timer.invalidate()
        alert.window.orderOut(nil)
        if NSRunningApplication.current.isActive {
            restoreFront(previous,from:NSRunningApplication.current)
        }
    }
    return alert.runModal() == .alertSecondButtonReturn
}

func approveSend(_ chat: String, _ text: String) -> Bool {
    approvePortable(chat, text: text, checkRow: false)
}

// MARK: - Independent chat windows. The AX + WindowServer identity remains
// available even when WeChat does not share the pixels of the main window.
func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
    else { return nil }
    return value
}

func axText(_ element: AXUIElement, _ attribute: String) -> String {
    axValue(element, attribute) as? String ?? ""
}

let physicalActions: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
func hardwareInput() -> [UInt32] {
    physicalActions.map {
        CGEventSource.counterForEventType(.hidSystemState, eventType: $0)
    }
}

func exactWindowTitle(_ value: String, _ target: String) -> Bool {
    !target.isEmpty && !["微信", "微信 (WeChat)", "WeChat", "Weixin", "设置", "聊天记录"].contains(target)
        && value.precomposedStringWithCanonicalMapping == target.precomposedStringWithCanonicalMapping
}

// MARK: - Open an independent chat, without moving or owning the system pointer.
// This path only knows a contact title. It never receives the message body.
extension ChatSurface {
    static func windows(_ app: NSRunningApplication) throws -> [ChatSurface] {
        guard !app.isTerminated,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String:Any]]
        else { throw UIProblem("window_changed") }
        return rows.compactMap { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let layer = row[kCGWindowLayer as String] as? Int,
                  let b = row[kCGWindowBounds as String] as? [String:CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
                  w > 30, h > 20, (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return ChatSurface(id: id, frame: CGRect(x:x, y:y, width:w, height:h), layer: layer,
                               title: row[kCGWindowName as String] as? String ?? "")
        }
    }

    // The opener supplies only the search result and current conversation hit regions. Coordinates
    // are in the named window's client area, never absolute desktop positions.
    func select(_ app: NSRunningApplication, count: Int, point: CGPoint, input: [UInt32],
                front: NSRunningApplication) throws {
        guard [1,2].contains(count), (layer == 0 || (layer == 3 && count == 1)),
              CGRect(origin: .zero, size: frame.size).insetBy(dx: 10, dy: 10).contains(point)
        else { throw UIProblem("search_layout_unknown") }
        let location = NSPoint(x: point.x, y: CGFloat(CGDisplayPixelsHigh(CGMainDisplayID())) - point.y)
        let events: [CGEvent] = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { kind in
            guard let native = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(id),
                        context: nil, eventNumber: count, clickCount: count, pressure: kind == .leftMouseDown ? 1 : 0),
                  native.windowNumber == Int(id), let event = native.cgEvent, event.location == point
            else { throw UIProblem("event_unavailable") }
            return event
        }
        guard !front.isTerminated, NSWorkspace.shared.frontmostApplication == front,
              (layer == 0 || (front == app && app.isActive)),
              hardwareInput() == input, try Self.windows(app).contains(self)
        else { throw UIProblem("window_changed") }
        if layer == 3 {
            let present = try Self.windows(app)
            let hit = CGPoint(x:frame.minX + point.x, y:frame.minY + point.y)
            guard point == Self.resultPoint,
                  Self.searchPanel(in:present.filter { $0.layer == 3 },original:self) == self,
                  !present.contains(where: { $0.id != id && $0.layer >= 3 && $0.frame.insetBy(dx:-10,dy:-10).contains(hit) })
            else { throw UIProblem("search_layout_unknown") }
        }
        events[0].postToPid(app.processIdentifier)
        wait(23)
        events[1].postToPid(app.processIdentifier)
        wait(30)
        guard hardwareInput() == input, NSWorkspace.shared.frontmostApplication == front
        else { throw UIProblem("user_input_detected") }
    }
}

// Use the same resolver for new MCP servers and already-running 3.3.x clients.
// The helper sees only a title, an opaque account binding and row metadata.
struct OrderCheck {
    let server: URL
    let title: String
    let plan: Reply

    static func request(_ script: URL, _ object: Reply) throws -> Reply {
        let task = Process(), writer = Pipe(), reader = Pipe()
        defer {
            try? writer.fileHandleForWriting.close()
            try? reader.fileHandleForReading.close()
        }
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-IB", script.path, "--window-order"]
        task.standardInput = writer
        task.standardOutput = reader
        task.standardError = FileHandle.nullDevice
        let input = try JSONSerialization.data(withJSONObject: object)
        guard input.count <= 4096 else { throw UIProblem("auto_open_ambiguous") }
        do {
            try task.run()
            try writer.fileHandleForWriting.write(contentsOf: input)
            try writer.fileHandleForWriting.close()
        } catch { throw UIProblem("selection_not_verified") }
        let deadline = Date(timeIntervalSinceNow: 17)
        while task.isRunning && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.035))
        }
        if task.isRunning { task.terminate(); throw UIProblem("selection_not_verified") }
        guard task.terminationStatus == 0, let data = try reader.fileHandleForReading.read(upToCount: 4096),
              let reply = try? JSONSerialization.jsonObject(with: data) as? Reply
        else { throw UIProblem("selection_not_verified") }
        if let code = reply["error"] as? String {
            throw UIProblem(["auto_open_ambiguous","existing_draft"].contains(code) ? code : "selection_not_verified")
        }
        return reply
    }

    init(_ title: String) throws {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(),
              executable.lastPathComponent == "wechat-cli4x",
              executable.deletingLastPathComponent().lastPathComponent == "bin" else { throw UIProblem("open_detached_chat") }
        let root = executable.deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("server.py")
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.appendingPathComponent("plain/session.db").path),
              script.resolvingSymlinksInPath() == script,
              [root, script, executable].allSatisfy({ url in
                  guard let a = try? manager.attributesOfItem(atPath: url.path),
                        let mode = a[.posixPermissions] as? NSNumber, let uid = a[.ownerAccountID] as? NSNumber
                  else { return false }
                  return uid.uint32Value == getuid() && mode.intValue & 0o022 == 0
              }) else { throw UIProblem("open_detached_chat") }
        server = script
        self.title = title
        plan = try Self.request(script, ["phase":"plan", "title":title])
        guard plan["ready"] as? Bool == true, (plan["token"] as? String)?.count == 64 else {
            throw UIProblem("selection_not_verified")
        }
    }

    func verify(_ selected: Int) throws {
        var request = plan
        request["phase"] = "selected"
        request["selected_ms"] = selected
        request["title"] = title
        let result = try Self.request(server, request)
        guard result["selected"] as? Bool == true, let token = result["token"] as? String,
              token == plan["token"] as? String else { throw UIProblem("selection_not_verified") }
    }
}

struct ChatOpener {
    let app: NSRunningApplication
    let owner: AXUIElement
    let main: AXUIElement
    let surface: ChatSurface
    let search: AXUIElement
    let title: String
    private let order: OrderCheck?

    init(_ app: NSRunningApplication, _ title: String, token: String?, portable: Bool = false) throws {
        if portable && !CGPreflightScreenCaptureAccess() { throw UIProblem("screen_permission_missing") }
        guard exactWindowTitle(title, title), !["设置","搜索","聊天记录","聊天文件","通讯录","朋友圈","收藏","文件","视频通话"].contains(title),
              !app.isHidden, let url = app.bundleURL,
              let version = Bundle(url: url)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String,
              version.hasPrefix("4.2.") else { throw UIProblem("open_detached_chat") }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        let mainNames = ["微信","微信 (WeChat)","WeChat","Weixin"]
        let all = axValue(owner,"AXWindows") as? [AXUIElement] ?? []
        let matches = all.filter { mainNames.contains(axText($0,"AXTitle")) }
        guard matches.count == 1, let main = matches.first,
              axValue(main,"AXMinimized") as? Bool == false,
              axValue(main,"AXFullScreen") as? Bool != true,
              axValue(main,"AXModal") as? Bool != true,
              (axValue(main,"AXSheets") as? [AXUIElement] ?? []).isEmpty,
              all.allSatisfy({ axText($0,"AXSubrole") == "AXStandardWindow" })
        else { throw UIProblem("main_window_busy") }
        let surfaces = try ChatSurface.windows(app)
        let primary = surfaces.filter { $0.layer == 0 && $0.title == axText(main,"AXTitle") }
        guard primary.count == 1, let surface = primary.first,
              surface.frame.width >= 680, surface.frame.height >= 440,
              !surfaces.contains(where: { $0.layer == 3 || $0.layer == 21 }),
              let bar = axValue(owner, "AXMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID()
        else { throw UIProblem("main_window_busy") }
        let items = axValue(bar as! AXUIElement, "AXChildren") as? [AXUIElement] ?? []
        let commands = items.filter { ["编辑","Edit"].contains(axText($0,"AXTitle")) }
            .flatMap { axValue($0,"AXChildren") as? [AXUIElement] ?? [] }
            .flatMap { axValue($0,"AXChildren") as? [AXUIElement] ?? [] }
            .filter { ["搜索","Search"].contains(axText($0,"AXTitle")) &&
                        axText($0,"AXMenuItemCmdChar").uppercased() == "F" }
        guard commands.count == 1, let search = commands.first, axValue(search,"AXEnabled") as? Bool == true
        else { throw UIProblem("search_unavailable") }
        self.app = app
        self.owner = owner
        self.main = main
        self.search = search
        self.surface = surface
        self.title = title
        self.order = portable ? nil : try OrderCheck(title)
        if let expected = token, self.order?.plan["token"] as? String != expected {
            throw UIProblem("auto_open_ambiguous")
        }
    }

    func checkMain(_ input: [UInt32], front: NSRunningApplication? = nil) throws {
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
        let expected = front ?? app
        guard !app.isTerminated, !expected.isTerminated,
              NSWorkspace.shared.frontmostApplication == expected, app.isActive == (expected == app),
              let focus = axValue(owner,"AXFocusedWindow"), CFEqual(focus, main),
              let primary = axValue(owner,"AXMainWindow"), CFEqual(primary, main),
              axText(main, "AXTitle") == surface.title,
              (axValue(main,"AXSheets") as? [AXUIElement] ?? []).isEmpty,
              try ChatSurface.windows(app).contains(surface)
        else { throw UIProblem("window_changed") }
    }

    func activateMain(_ input: [UInt32]) throws {
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
        if !app.isActive {
            if #available(macOS 14.0, *) { NSApplication.shared.yieldActivation(to:app) }
            _ = app.activate(options: [])
            let until = Date(timeIntervalSinceNow: 0.9)
            while !app.isActive && Date() < until {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))
            }
        }
        if let focus = axValue(owner, "AXFocusedWindow"), !CFEqual(focus, main) {
            guard hardwareInput() == input, app.isActive,
                  AXUIElementPerformAction(main, "AXRaise" as CFString) == .success
            else { throw UIProblem("main_window_busy") }
            wait(160)
        }
        try checkMain(input)
        guard let wins = axValue(owner, "AXWindows") as? [AXUIElement],
              wins.allSatisfy({ axText($0,"AXSubrole") == "AXStandardWindow" }),
              !(try ChatSurface.windows(app)).contains(where: { $0.layer == 3 || $0.layer == 21 })
        else { throw UIProblem("main_window_busy") }
    }

    // On Mac WeChat 4.2 Find creates a separate, untitled AXDialog on layer 3.
    // Its height changes when results arrive. Reject any other panel or layout.
    func panel(_ input: [UInt32], _ original: ChatSurface? = nil) throws -> ChatSurface {
        try checkMain(input)
        let dialogs = (axValue(owner,"AXWindows") as? [AXUIElement] ?? []).filter {
            axText($0,"AXSubrole") != "AXStandardWindow"
        }
        let windows = try ChatSurface.windows(app)
        let panels = windows.filter { $0.layer == 3 }
        guard panels.count == dialogs.count, !windows.contains(where: { $0.layer == 21 }),
              dialogs.allSatisfy({ axText($0,"AXSubrole") == "AXDialog" && axText($0,"AXTitle").isEmpty }),
              let panel = ChatSurface.searchPanel(in:panels, original:original),
              abs(panel.frame.minX - surface.frame.minX - 48) <= 6,
              abs(panel.frame.minY - surface.frame.minY - 35) <= 6,
              (245...530).contains(panel.frame.width), panel.frame.height > 100,
              panel.frame.maxX < surface.frame.maxX - 250
        else { throw UIProblem("search_layout_unknown") }
        return panel
    }

    // A matched group can add a persistent, adjacent preview. Only the
    // previously pinned search panel may receive input. Never assume that
    // the frontmost layer-3 window is the search panel.
    func readyPanel(_ input: [UInt32], _ original: ChatSurface) throws -> ChatSurface {
        let until = ProcessInfo.processInfo.systemUptime + 0.42
        repeat {
            do { return try panel(input, original) }
            catch let e as UIProblem where e.code == "search_layout_unknown" {
                try checkMain(input)
                // AX and WindowServer publish show/hide notifications separately.
                // Do nothing while their views disagree.
                wait(34)
            }
        } while ProcessInfo.processInfo.systemUptime < until
        throw UIProblem("search_layout_unknown")
    }

    // The title goes to the verified Find panel as Unicode. The pasteboard is only
    // borrowed to check the selected query, and restored before choosing a result.
    func query(_ input: [UInt32], initial: ChatSurface) throws {
        let board = NSPasteboard.general
        let clip = Clip()
        let saved = board.changeCount
        try clip.save()
        let units = Array(title.utf16)
        guard !units.isEmpty, units.count <= 256, !title.contains("\n") else {
            throw UIProblem("auto_open_ambiguous")
        }
        let events: [CGEvent] = try [true,false].map { down in
            guard let event = CGEvent(keyboardEventSource:nil, virtualKey:0, keyDown:down)
            else { throw UIProblem("event_unavailable") }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            return event
        }
        func ensureQuery() throws {
            _ = try readyPanel(input,initial)
            guard board.changeCount == saved else { throw UIProblem("clipboard_changed") }
        }
        try ensureQuery()
        for event in events { event.postToPid(app.processIdentifier) }
        wait(38)
        try ensureQuery()
        try processKey(app,0,.maskCommand)
        wait(32)
        try ensureQuery()
        try processKey(app,8,.maskCommand)
        for _ in 0..<24 {
            wait(12)
            if board.changeCount != saved && board.string(forType:.string) != nil { break }
        }
        let copy = board.changeCount
        guard copy != saved, board.string(forType:.string) == title, board.changeCount == copy
        else { throw UIProblem("query_not_verified") }
        defer { if board.changeCount == copy { clip.restore() } }
        _ = try readyPanel(input,initial)
        try processKey(app,124)
    }

    func find(_ input: [UInt32]) throws -> (ChatSurface, Int) {
        try checkMain(input)
        guard AXUIElementPerformAction(search,"AXPress" as CFString) == .success
        else { throw UIProblem("search_unavailable") }
        let deadline = Date(timeIntervalSinceNow: 1.2)
        var presented: ChatSurface?
        repeat {
            wait(22)
            guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
            presented = try? panel(input)
        } while presented == nil && Date() < deadline
        guard let initial = presented else { throw UIProblem("search_layout_unknown") }
        // Escape is scoped to the exact search popup this call just created.
        defer {
            if (try? panel(input,initial)) != nil { try? processKey(app,53) }
        }
        wait(25)
        let began = ProcessInfo.processInfo.systemUptime
        try query(input,initial:initial)
        // Wait for the result panel, not the initial recent-search menu. A changing
        // panel can never authorize the next step. Do not use Return in Find.
        var results = try readyPanel(input,initial)
        var stable = 0
        for _ in 0..<22 {
            wait(45)
            let current = try readyPanel(input,initial)
            stable = current == results ? stable + 1 : 0
            results = current
            if stable >= 4 && results.frame.height != initial.frame.height {
                let extra = try ChatSurface.windows(app).filter { $0.layer == 3 }.count > 1
                if !extra || ProcessInfo.processInfo.systemUptime - began > 0.65 { break }
            }
        }
        guard stable >= 4, results.frame.height != initial.frame.height,
              try readyPanel(input,initial) == results else { throw UIProblem("query_not_verified") }
        var selected = Int(Date().timeIntervalSince1970 * 1000)
        // The group preview can consume the first press and dismiss only
        // itself. A second press is possible only after witnessing exactly
        // that transition, on the very same, now solitary, result panel.
        let layers = try ChatSurface.windows(app).filter { $0.layer == 3 }
        guard ChatSurface.searchPanel(in:layers,original:results) == results else {
            throw UIProblem("window_changed")
        }
        var previewWasVisible = layers.count == 2
        try results.select(app,count:1,point:ChatSurface.resultPoint,input:input,front:app)
        for _ in 0..<18 {
            wait(30)
            try checkMain(input)
            let current = try ChatSurface.windows(app)
            if !current.contains(where: { $0.layer == 3 || $0.layer == 21 }) {
                return (results,selected)
            }
            if previewWasVisible, current.filter({ $0.layer == 3 }) == [results] {
                previewWasVisible = false
                wait(115)
                try checkMain(input)
                let stable = try ChatSurface.windows(app)
                if !stable.contains(where: { $0.layer == 3 || $0.layer == 21 }) {
                    return (results,selected)
                }
                guard stable.filter({ $0.layer == 3 }) == [results],
                      try panel(input,initial) == results else { throw UIProblem("window_changed") }
                selected = Int(Date().timeIntervalSince1970 * 1000)
                try results.select(app,count:1,point:ChatSurface.resultPoint,input:input,front:app)
            }
        }
        throw UIProblem("selection_not_verified")
    }

    // No snapshot, account data or message body goes through this code path.
    // OCR is evidence only when the header AND the first row match, with no
    // second matching visible row. A non-shareable window is never captured.
    private func firstRowVerified(_ result: ChatSurface) throws -> Bool {
        guard let win = wechatWindows().first(where: { $0.id == surface.id && $0.bounds == surface.frame })
        else { throw UIProblem("window_changed") }
        guard !win.sharingDisabled, let image = screenshot(win) else { return false }
        let lines = ocr(image)
        let x0 = result.frame.minX - surface.frame.minX
        let y0 = result.frame.minY - surface.frame.minY
        let labels = lines.filter {
            let x = CGFloat($0.x) * win.bounds.width
            let y = CGFloat(1 - $0.centerNY) * win.bounds.height
            return x > x0 + 30 && x < x0 + result.frame.width - 40 && y > y0 + 10 &&
                strictText($0.text) == title
        }
        guard labels.count <= 1 else { throw UIProblem("ambiguous_window") }
        guard hasSearchBox(lines), strictText(headerText(lines)) == title,
              let label = labels.first else { return false }
        let offset = CGFloat(1 - label.centerNY) * win.bounds.height - y0
        guard (15...45).contains(offset) else { throw UIProblem("selection_not_verified") }
        return true
    }

    // Only the portable profile can use an owner-confirmed selection. Never
    // fall back to it if the original profile's live order check failed.
    func openPortable(_ input: inout [UInt32], previous: NSRunningApplication,
                      approval: (Bool) -> Bool?) throws -> ChatWindow {
        guard order == nil, !previous.isTerminated else { throw UIProblem("window_changed") }
        let oldIDs = Set(try ChatSurface.windows(app).map(\.id))
        try activateMain(input)
        let (panel,_) = try find(input)
        try checkMain(input)
        let proven = try firstRowVerified(panel)
        try checkMain(input)
        // A prompt is the only time physical input is expected. In the
        // automatic open-only case retain the original input counters.
        if let approved = approval(!proven) {
            let atDecision = hardwareInput()
            let own = NSRunningApplication.current
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front == own || front == app || front == previous else { throw UIProblem("user_input_detected") }
            if own.isActive { restoreFront(previous,from:own) }
            input = atDecision
            guard approved else { throw UIProblem("cancelled") }
            guard try idleInput() == atDecision else { throw UIProblem("user_input_detected") }
        } else {
            guard proven else { throw UIProblem("selection_not_verified") }
            try checkMain(input)
        }
        if app.isActive { restoreFront(previous,from:app) }
        let until = Date(timeIntervalSinceNow: 1.0)
        while NSWorkspace.shared.frontmostApplication != previous && Date() < until {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        try checkMain(input,front:previous)
        if proven, try !firstRowVerified(panel) { throw UIProblem("selection_not_verified") }
        return try detach(input,previous:previous,oldIDs:oldIDs,panel:panel)
    }

    func open(_ input: [UInt32], previous: NSRunningApplication?) throws -> ChatWindow {
        guard let order = order, let previous = previous, !previous.isTerminated
        else { throw UIProblem("window_changed") }
        let oldIDs = Set(try ChatSurface.windows(app).map(\.id))
        try activateMain(input)
        let (panel,selected) = try find(input)
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
        // Give back the desktop while the original bridge checks its live local session index.
        restoreFront(previous,from:app)
        try order.verify(selected)
        return try detach(input, previous:previous, oldIDs:oldIDs, panel:panel)
    }

    private func detach(_ input: [UInt32], previous: NSRunningApplication, oldIDs: Set<CGWindowID>,
                        panel: ChatSurface) throws -> ChatWindow {
        guard hardwareInput() == input,
              let current = NSWorkspace.shared.frontmostApplication,
              current == previous else { throw UIProblem("user_input_detected") }
        let fresh = try ChatSurface.windows(app)
        guard fresh.contains(surface), Set(fresh.filter { $0.layer == 0 }.map(\.id)).isSubset(of:oldIDs)
        else { throw UIProblem("window_changed") }
        // The second phase targets the already identified main window in the
        // background. It never needs a global mouse event or an app activation.
        try checkMain(input,front:previous)
        guard !fresh.contains(where: { $0.layer == 3 || $0.layer == 21 }),
              try ChatWindow.locate(app,title:title) == nil else { throw UIProblem("window_changed") }
        let point = CGPoint(x: panel.frame.minX - surface.frame.minX + 147,
                            y: panel.frame.minY - surface.frame.minY + 46)
        try surface.select(app,count:1,point:point,input:input,front:previous)
        try checkMain(input,front:previous)
        let between = try ChatSurface.windows(app)
        guard !between.contains(where: { $0.layer == 3 || $0.layer == 21 ||
                                      ($0.layer == 0 && !oldIDs.contains($0.id)) })
        else { throw UIProblem("window_changed") }
        try surface.select(app,count:2,point:point,input:input,front:previous)
        let deadline = Date(timeIntervalSinceNow: 1.8)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow:0.065))
            guard hardwareInput() == input, NSWorkspace.shared.frontmostApplication == previous
            else { throw UIProblem("user_input_detected") }
            let ids = Set(try ChatSurface.windows(app).filter { $0.layer == 0 }.map(\.id)).subtracting(oldIDs)
            if ids.count == 1, let chat = try? ChatWindow.locate(app,title:title),
               ids.contains(chat.id), !CFEqual(chat.window,main) {
                try chat.verifyIdentity(input,front:previous)
                return chat
            }
        } while Date() < deadline
        throw UIProblem("window_not_verified")
    }
}


struct ChatWindow {
    let app: NSRunningApplication
    let owner: AXUIElement
    let window: AXUIElement
    let id: CGWindowID
    let title: String

    static func locate(_ app: NSRunningApplication, title: String, files: Bool = false) throws -> ChatWindow? {
        guard (title == "聊天文件") == files else { throw UIProblem("window_not_verified") }
        guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
        let owner = AXUIElementCreateApplication(app.processIdentifier)
        let all = axValue(owner, "AXWindows") as? [AXUIElement] ?? []
        let matches = all.filter { exactWindowTitle(axText($0, "AXTitle"), title) &&
            axText($0, "AXSubrole") == "AXStandardWindow" }
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1, let window = matches.first else { throw UIProblem("ambiguous_window") }
        guard axValue(window, "AXMinimized") as? Bool == false else { throw UIProblem("window_minimized") }
        let ids = matchingIDs(app, title)
        guard ids.count == 1, let id = ids.first else { throw UIProblem("window_not_verified") }
        return ChatWindow(app: app, owner: owner, window: window, id: id, title: title)
    }

    private static func matchingIDs(_ app: NSRunningApplication, _ title: String) -> [CGWindowID] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String:Any]] ?? []
        return info.compactMap { item in
            guard item[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
                  item[kCGWindowLayer as String] as? Int == 0,
                  let name = item[kCGWindowName as String] as? String,
                  exactWindowTitle(name, title) else { return nil }
            return item[kCGWindowNumber as String] as? CGWindowID
        }
    }

    func verifyIdentity(_ input: [UInt32], front: NSRunningApplication) throws {
        guard !app.isTerminated, !front.isTerminated, NSWorkspace.shared.frontmostApplication == front,
              app.isActive == (front == app),
              let focused = axValue(owner, "AXFocusedWindow"), CFEqual(focused, window),
              let main = axValue(owner, "AXMainWindow"), CFEqual(main, window),
              exactWindowTitle(axText(window, "AXTitle"), title),
              Self.matchingIDs(app, title) == [id],
              (axValue(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty
        else { throw UIProblem("window_changed") }
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
    }

    // Background identity is enough to confirm an opening. Keys require actual foreground focus.
    func verify(_ input: [UInt32]) throws {
        guard app.isActive else { throw UIProblem("wechat_not_frontmost") }
        try verifyIdentity(input,front:app)
    }

    // Only the intended process receives the keystroke. Never post global input.
    func key(_ code: CGKeyCode, _ input: [UInt32], _ flags: CGEventFlags = []) throws {
        try verify(input)
        try processKey(app, code, flags)
    }

    // Consult WeChat's own Edit menu after selecting the current editor contents.
    // Unknown, disabled or contradictory menu states cannot authorize submission.
    func editorActions() throws -> [String: AXUIElement] {
        guard let bar = axValue(owner, "AXMenuBar") else { throw UIProblem("editor_unavailable") }
        let items = axValue(bar as! AXUIElement, "AXChildren") as? [AXUIElement] ?? []
        var actions: [String: AXUIElement] = [:]
        // WeChat 4.2 puts Select All under File and Copy/Cut under Edit.
        let titles = ["A": ["全选", "Select All"], "C": ["拷贝", "复制", "Copy"], "X": ["剪切", "Cut"]]
        for item in items where ["文件", "File", "编辑", "Edit"].contains(axText(item, "AXTitle")) {
            for menu in axValue(item, "AXChildren") as? [AXUIElement] ?? [] {
                for action in axValue(menu, "AXChildren") as? [AXUIElement] ?? [] {
                    let shortcut = axText(action, "AXMenuItemCmdChar").uppercased()
                    if titles[shortcut]?.contains(axText(action, "AXTitle")) == true {
                        actions[shortcut] = action
                    }
                }
            }
        }
        guard actions.count == 3 else { throw UIProblem("editor_unavailable") }
        return actions
    }
}

func processKey(_ app: NSRunningApplication, _ code: CGKeyCode, _ flags: CGEventFlags = []) throws {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    else { throw UIProblem("event_unavailable") }
    for event in [down, up] {
        event.flags = flags
        event.postToPid(app.processIdentifier)
    }
}

func restoreFront(_ previous: NSRunningApplication?, from app: NSRunningApplication) {
    // Respect an intentional switch to another application.
    if let previous = previous, !previous.isTerminated, previous != app, app.isActive,
       NSWorkspace.shared.frontmostApplication == app {
        if #available(macOS 14.0, *) { NSApplication.shared.yieldActivation(to: previous) }
        _ = previous.activate(options: [])
    }
}

func enabled(_ actions: [String: AXUIElement], _ name: String) throws -> Bool {
    guard let element = actions[name], let value = axValue(element, "AXEnabled") as? Bool
    else { throw UIProblem("editor_unavailable") }
    return value
}

func idleInput() throws -> [UInt32] {
    let deadline = Date(timeIntervalSinceNow: 4)
    repeat {
        let idle = physicalActions.allSatisfy {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) > 0.75
        }
        let held = CGEventSource.flagsState(.hidSystemState).intersection([.maskShift,.maskControl,.maskAlternate,.maskCommand])
        let dragging = [CGMouseButton.left, .right, .center].contains {
            CGEventSource.buttonState(.hidSystemState, button: $0)
        }
        if idle && held.isEmpty && !dragging { return hardwareInput() }
        wait(100)
    } while Date() < deadline
    throw UIProblem("user_input_detected")
}

// Keep the exact AX object alive until the original MCP process acknowledges
// its own new outgoing row. There is no general "close this title" command.
final class PendingClose {
    var attachment: TransferCopy?
    private var target: ChatWindow?
    private var frame: CGRect?
    private var input: [UInt32] = []
    private(set) var state = "not_requested"

    // Return was already posted. Nothing below may turn an uncertain delivery
    // into a pre-submit failure. An empty editor is necessary, never sufficient.
    func prepare(_ chat: ChatWindow, _ stamp: [UInt32], _ actions: [String: AXUIElement]) {
        state = "editor_unverified"
        do {
            try chat.verify(stamp)
            guard try enabled(actions, "A") else { return }
            try chat.key(0, stamp, .maskCommand)
            wait(100)
            try chat.verify(stamp)
            guard try enabled(actions, "A"), try !enabled(actions, "C"), try !enabled(actions, "X") else {
                try? chat.key(124, stamp) // collapse only, never delete a remaining draft
                return
            }
            arm(chat, stamp)
        } catch { state = "window_changed" }
    }

    private func arm(_ chat: ChatWindow, _ stamp: [UInt32]) {
        guard let bounds = wechatWindows().first(where: { $0.id == chat.id })?.bounds else {
            state = "window_changed"
            return
        }
        target = chat
        frame = bounds
        input = stamp
        state = "awaiting_receipt"
    }

    // Only the close control owned by the original chat can receive AXPress.
    // Avoid keyboard shortcuts: another window may already be in front.
    private func closeOriginal(_ chat: ChatWindow) -> String {
        guard !chat.app.isTerminated,
              let current = try? ChatWindow.locate(chat.app, title: chat.title),
              current.id == chat.id, CFEqual(current.window, chat.window),
              let bounds = wechatWindows().first(where: { $0.id == chat.id })?.bounds,
              bounds == frame, axValue(chat.window, "AXFullScreen") as? Bool != true,
              axValue(chat.window, "AXModal") as? Bool != true,
              (axValue(chat.window, "AXSheets") as? [AXUIElement] ?? []).isEmpty,
              let children = axValue(chat.window, "AXChildren") as? [AXUIElement],
              !children.contains(where: { axText($0, "AXRole") == "AXSheet" })
        else { return "window_changed" }
        guard let raw = axValue(chat.window, "AXCloseButton"),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { return "close_unavailable" }
        let button = raw as! AXUIElement
        guard children.contains(where: { CFEqual($0, button) }),
              axText(button, "AXRole") == "AXButton", axText(button, "AXSubrole") == "AXCloseButton",
              axValue(button, "AXEnabled") as? Bool == true
        else { return "close_unavailable" }
        let previous = NSWorkspace.shared.frontmostApplication
        let stamp = hardwareInput()
        guard !interrupted(chat), let previous = previous,
              axText(chat.window, "AXTitle") == chat.title else { return "user_active" }
        guard AXUIElementPerformAction(button, "AXPress" as CFString) == .success else {
            return "close_unavailable"
        }
        defer {
            if hardwareInput() == stamp { restoreFront(previous, from: chat.app) }
        }
        let deadline = Date(timeIntervalSinceNow: 0.9)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            if let windows = axValue(chat.owner, "AXWindows") as? [AXUIElement],
               !windows.contains(where: { CFEqual($0, chat.window) }),
               !wechatWindows().contains(where: { $0.id == chat.id }) { return "closed" }
        } while Date() < deadline
        return "close_unconfirmed"
    }

    private var leftWeChat = false
    private var reactivated = false
    @objc private func activated(_ notice: Notification) {
        guard let app = notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let target = target else { return }
        if app.processIdentifier == target.app.processIdentifier { reactivated = true }
    }

    private func interrupted(_ chat: ChatWindow) -> Bool {
        if reactivated { return true }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != chat.app.processIdentifier {
            leftWeChat = true
            return false
        }
        return leftWeChat || hardwareInput() != input
    }

    // The parent writes a single C only after matching the outgoing database
    // record. EOF, timeout, malformed input or user takeover leave the window.
    func awaitReceipt() -> String {
        guard let chat = target else { return state }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(activated(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        defer { center.removeObserver(self) }
        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let deadline = Date(timeIntervalSinceNow: 130)
        var cancelled = false
        repeat {
            if !cancelled && interrupted(chat) { cancelled = true }
            let ready = poll(&fd, 1, 0)
            if ready > 0 {
                var byte: UInt8 = 0
                guard read(STDIN_FILENO, &byte, 1) == 1, byte == UInt8(ascii: "C") else { return "not_confirmed" }
                attachment?.remove()
                return cancelled ? "user_active" : closeOriginal(chat)
            }
            if ready < 0 && errno != EINTR { return "not_confirmed" }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        } while Date() < deadline
        return "not_confirmed"
    }
}

func keyboardSend(_ target: ChatWindow, text: String, input: [UInt32], cleanup: PendingClose?,
                  file: VerifiedUpload? = nil) throws -> Reply {
    let app = target.app
    guard hardwareInput() == input, !app.isTerminated else { throw UIProblem("user_input_detected") }
    let prior = app.isActive ? axValue(target.owner, "AXFocusedWindow") : nil
    defer {
        // If another WeChat window was originally active, put it back now,
        // without waiting for database sync or raising any unrelated app.
        if let prior = prior, !CFEqual(prior, target.window),
           CFGetTypeID(prior) == AXUIElementGetTypeID(), app.isActive,
           let current = axValue(target.owner, "AXFocusedWindow"), CFEqual(current, target.window),
           hardwareInput() == input {
            _ = AXUIElementPerformAction(prior as! AXUIElement, "AXRaise" as CFString)
        }
    }
    if !app.isActive {
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
        if #available(macOS 14.0, *) { NSApplication.shared.yieldActivation(to: app) }
        _ = app.activate(options: [])
        let deadline = Date(timeIntervalSinceNow: 1.0)
        while !app.isActive && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
    }
    guard app.isActive, hardwareInput() == input else { throw UIProblem("wechat_not_frontmost") }
    func focusEditor() throws {
        guard let bar = axValue(target.owner, "AXMenuBar") else { throw UIProblem("window_not_verified") }
        var entries: [AXUIElement] = []
        for item in axValue(bar as! AXUIElement, "AXChildren") as? [AXUIElement] ?? []
                where ["窗口", "Window"].contains(axText(item, "AXTitle")) {
            for menu in axValue(item, "AXChildren") as? [AXUIElement] ?? [] {
                entries += (axValue(menu, "AXChildren") as? [AXUIElement] ?? []).filter {
                    exactWindowTitle(axText($0, "AXTitle"), target.title) && axText($0,"AXMenuItemCmdChar").isEmpty
                }
            }
        }
        guard app.isActive, hardwareInput() == input, entries.count == 1,
              AXUIElementPerformAction(entries[0], "AXPress" as CFString) == .success
        else { throw UIProblem("window_not_verified") }
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow:0.07))
    let actions = try target.editorActions()
    // A window created in the background may initially have no insertion point.
    if let current = axValue(target.owner,"AXFocusedWindow"), !CFEqual(current,target.window) {
        try focusEditor()
    } else if try !enabled(actions,"A") {
        try focusEditor()
    }
    let deadline = Date(timeIntervalSinceNow:0.75)
    repeat {
        RunLoop.main.run(until: Date(timeIntervalSinceNow:0.04))
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
        if (try? target.verify(input)) != nil, try enabled(actions,"A") { break }
    } while Date() < deadline
    try target.verify(input)
    guard try enabled(actions, "A") else { throw UIProblem("editor_unavailable") }
    try target.key(0, input, .maskCommand)  // select all, no deletion
    wait(120)
    let occupied = try enabled(actions, "C") || enabled(actions, "X")
    try target.key(124, input)  // collapse selection before inserting anything
    guard !occupied else { throw UIProblem("existing_draft") }
    if let file = file {
        return try pasteVerifiedFile(file,target:target,input:input,actions:actions,cleanup:cleanup)
    }

    let board = NSPasteboard.general
    let originalVersion = board.changeCount
    let clip = Clip()
    try clip.save()
    try target.verify(input)
    guard board.changeCount == originalVersion else { throw UIProblem("clipboard_changed") }
    clip.set(text)
    var ownedVersion = board.changeCount
    defer {
        if board.changeCount == ownedVersion { clip.restore() }
    }
    guard board.string(forType: .string) == text else { throw UIProblem("clipboard_changed") }
    try target.key(9, input, .maskCommand)
    wait(165)
    try target.key(0, input, .maskCommand)
    wait(125)
    guard try enabled(actions, "C"), try enabled(actions, "X") else { throw UIProblem("draft_not_verified") }
    guard board.changeCount == ownedVersion else { throw UIProblem("clipboard_changed") }
    try target.key(8, input, .maskCommand)
    for _ in 0..<18 {
        wait(30)
        if board.changeCount != ownedVersion && board.string(forType: .string) != nil { break }
    }
    let copiedVersion = board.changeCount
    let draft = board.string(forType: .string)
    guard copiedVersion != ownedVersion, draft == text, board.changeCount == copiedVersion
    else { throw UIProblem("draft_not_verified") }
    ownedVersion = copiedVersion
    guard board.pasteboardItems?.count == 1,
          board.availableType(from: [.fileURL, .tiff, .png]) == nil
    else { throw UIProblem("draft_not_verified") }
    try target.key(124, input)
    wait(65)
    guard board.changeCount == ownedVersion else { throw UIProblem("clipboard_changed") }
    try target.key(36, input)   // sole submit point, after exact title and full draft check
    wait(180)
    cleanup?.prepare(target, input, actions)
    // An empty editor alone cannot prove delivery. The MCP checks the new DB row.
    return ["result":"submitted", "state":"send_outcome_unknown", "sent":NSNull(), "submitted":true,
            "retry":false, "route":"window_keyboard", "draft_verified":true]
}

// A portable client may use only the window UI and local confirmation.
// The separate open-only command passes no text, even during confirmation.
func portableOpen(_ app: NSRunningApplication, title: String, text: String? = nil, dry: Bool = false,
                  file: VerifiedUpload? = nil) throws -> Reply {
    guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
    if text == nil, try ChatWindow.locate(app,title:title) != nil {
        return ["state":"window_ready", "opened":false, "target_verified":true, "sent":false]
    }
    let opener = try ChatOpener(app,title,token:nil,portable:true)
    if dry {
        return ["state":"auto_open_available", "auto_open":true, "dry_run":true, "sent":false,
                "target_verified":false, "draft_checked":false, "local_confirmation":true, "route":"window_keyboard"]
    }
    var input = try idleInput()
    guard let previous = NSWorkspace.shared.frontmostApplication else { throw UIProblem("window_changed") }
    defer { if hardwareInput() == input { restoreFront(previous,from:app) } }
    let target: ChatWindow
    do {
        target = try opener.openPortable(&input,previous:previous) { needsRowCheck in
            if !needsRowCheck && text == nil { return nil }
            return approvePortable(title,text:text,checkRow:needsRowCheck,returnTo:previous,file:file != nil)
        }
    } catch let problem as UIProblem where problem.code == "cancelled" {
        return ["state":"cancelled", "sent":false, "target_verified":false, "retry":false]
    }
    guard let text = text else {
        return ["state":"window_ready", "opened":true, "target_verified":true, "sent":false]
    }
    try target.verifyIdentity(input,front:previous)
    var reply = try keyboardSend(target,text:text,input:input,cleanup:nil,file:file)
    reply["opened"] = true
    return reply
}

// Only the checked opening step may send a window-local selection event.
// The editor still receives only the verified per-process keystrokes below.
func guardedSend(_ app: NSRunningApplication, _ win: Win, _ chat: String,
                 _ text: String, dry: Bool, confirm: Bool, cleanup: PendingClose? = nil, token: String? = nil,
                 file: VerifiedUpload? = nil) throws -> Reply {
    guard !strictText(chat).isEmpty, !strictText(text).isEmpty, text.count <= 4000,
          !text.contains("\0") else { throw UIProblem("invalid_send_request") }
    var previous = NSWorkspace.shared.frontmostApplication
    var focusStamp: [UInt32]?
    func prepareFocus() throws -> [UInt32] {
        let atDecision = hardwareInput()
        let input = try idleInput()
        if confirm {
            guard input == atDecision, NSWorkspace.shared.frontmostApplication == previous
            else { throw UIProblem("user_input_detected") }
        } else { previous = NSWorkspace.shared.frontmostApplication }
        focusStamp = input
        return input
    }
    defer {
        if let stamp = focusStamp, hardwareInput() == stamp { restoreFront(previous, from: app) }
    }
    if let target = try ChatWindow.locate(app, title: chat) {
        if dry {
            return ["state":"preflight_ready", "route":"window_keyboard", "dry_run":true,
                    "sent":false, "target_verified":true, "draft_checked":false]
        }
        if confirm && !approvePortable(chat,text:text,checkRow:false,file:file != nil) {
            return ["state":"cancelled", "sent":false]
        }
        return try keyboardSend(target, text: text, input: prepareFocus(), cleanup: cleanup, file: file)
    }
    // A portable installation uses the UI only, never the live account index.
    // Retain the checked main-window fallback for unsupported WeChat versions.
    if confirm {
        do { return try portableOpen(app,title:chat,text:text,dry:dry,file:file) }
        catch let e as UIProblem where e.code == "open_detached_chat" { }
    }
    // Preflight probes capabilities without activating WeChat or changing the clipboard.
    if !confirm {
        do {
            let opener = try ChatOpener(app,chat,token:token)
            if dry {
                return ["state":"auto_open_available", "auto_open":true, "dry_run":true, "sent":false,
                        "target_verified":false, "draft_checked":false, "route":"window_keyboard",
                        "detail":"auto_open_available"]
            }
            let input = try prepareFocus()
            let prior = app.isActive ? axValue(opener.owner,"AXFocusedWindow") : nil
            let target = try opener.open(input,previous:previous)
            defer {
                if let prior = prior, CFGetTypeID(prior) == AXUIElementGetTypeID(), app.isActive,
                   hardwareInput() == input, !CFEqual(prior, target.window),
                   let current = axValue(target.owner, "AXFocusedWindow"), CFEqual(current, target.window) {
                    _ = AXUIElementPerformAction(prior as! AXUIElement, "AXRaise" as CFString)
                }
            }
            guard NSWorkspace.shared.frontmostApplication == previous, hardwareInput() == input
            else { throw UIProblem("user_input_detected") }
            var reply = try keyboardSend(target,text:text,input:input,cleanup:cleanup,file:file)
            reply["opened"] = true
            return reply
        } catch let problem as UIProblem where problem.code == "open_detached_chat" && focusStamp == nil {
            // Unsupported app or legacy installation. Only the exact visible header can qualify.
        }
    }
    // Main-window fallback is restricted to the already open, exactly matched chat.
    // It may be unavailable on versions of WeChat which suppress screen sharing.

    // Never use text OCR, type a path or fall back to the main window for attachments.
    if file != nil { throw UIProblem("open_detached_chat") }
    func usable() throws -> [Line] {
        let lines = try checkedFrame(win, chat: chat)
        guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
        guard inputAreaText(lines).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UIProblem("existing_draft")
        }
        return lines
    }
    do { _ = try usable() }
    catch let error as UIProblem where ["window_capture_blocked", "open_exact_chat", "no_visible_text",
                                        "screenshot_failed", "screen_permission_missing"].contains(error.code) {
        throw UIProblem("open_detached_chat")
    }
    if dry { return ["state":"preflight_ready", "dry_run":true, "sent":false, "route":"main_keyboard",
                     "target_verified":true, "draft_checked":true] }
    if confirm && !approveSend(chat, text) { return ["state":"cancelled", "sent":false] }
    let input = try prepareFocus()
    try bringFront(app)
    let before = try usable()
    guard input == hardwareInput() else { throw UIProblem("user_input_detected") }
    // If focus or OCR fails after paste, leave the draft for inspection. Never select-all/delete it.
    let clip = Clip()
    let originalVersion = NSPasteboard.general.changeCount
    try clip.save()
    guard NSPasteboard.general.changeCount == originalVersion else { throw UIProblem("clipboard_changed") }
    guard input == hardwareInput() else { throw UIProblem("user_input_detected") }
    try requireFront(app, win)
    clip.set(text)
    let version = NSPasteboard.general.changeCount
    defer { if NSPasteboard.general.changeCount == version { clip.restore() } }
    guard NSPasteboard.general.string(forType: .string) == text else { throw UIProblem("clipboard_changed") }
    try targetKey(app, win, 9, .maskCommand)
    wait(350)
    let pasted = try checkedFrame(win, chat: chat)
    guard inputAreaText(pasted).precomposedStringWithCanonicalMapping == text.precomposedStringWithCanonicalMapping
    else { throw UIProblem("draft_not_verified") }
    guard input == hardwareInput() else { throw UIProblem("user_input_detected") }
    guard NSPasteboard.general.changeCount == version else { throw UIProblem("clipboard_changed") }
    try targetKey(app, win, 36)
    wait(850)
    // After Return the outcome may be unknown. No retry, even on loss of focus or capture failure.
    let oldCount = visibleMessages(before).filter { $0["text"] == text }.count
    if let after = try? checkedFrame(win, chat: chat), inputAreaText(after).isEmpty,
       visibleMessages(after).filter({ $0["text"] == text }).count > oldCount {
        return ["result":"local_echo_confirmed", "state":"local_echo_confirmed", "sent":true,
                "delivery_verified":false, "route":"main_keyboard", "retry":false]
    }
    return ["result":"submitted", "state":"send_outcome_unknown", "sent":NSNull(), "submitted":true,
            "route":"main_keyboard", "retry":false]
}

// Fail closed for missing flags, strings and JSON numbers (0 bridges to Bool in Swift).
func explicitlyLive(_ payload: Reply) -> Bool {
    guard let flag = payload["dry_run"] as? NSNumber else { return false }
    return CFGetTypeID(flag) == CFBooleanGetTypeID() && !flag.boolValue
}

func sendFileRequest(_ request: Reply, app: NSRunningApplication, win: Win, chat: String,
                     confirm: Bool, cleanup: PendingClose? = nil) throws -> Reply {
    guard !chat.isEmpty, strictText(chat) == chat, chat.utf16.count <= 256, exactWindowTitle(chat,chat),
          !chat.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
          confirm ? request["target_token"] == nil : (request["target_token"] as? String)?.count == 64
    else { throw UIProblem("invalid_send_request") }
    let file = try VerifiedUpload(request)
    let dry = !explicitlyLive(request)
    var result = try guardedSend(app,win,chat,file.confirmation,dry:dry,confirm:confirm,cleanup:cleanup,
                                 token:request["target_token"] as? String,file:file)
    if dry { result["file_preflight"] = true }
    result["file"] = file.summary
    return result
}

func portableCommand(_ payload: Reply) throws -> Reply {
    let action = payload["action"] as? String ?? ""
    if action == "fetch_file" || action == "inspect_download" {
        return try AttachmentDownload.run(payload,database:true,inspect:action == "inspect_download")
    }
    if action == "download_file" {
        if payload["source_title"] != nil { return try AttachmentDownload.run(payload,database:false) }
        return try SelectedAttachment.download(payload)
    }
    guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
    guard let win = wechatWindows().first else { throw UIProblem("no_window") }
    if action == "status" {
        let state: String
        if let cg = screenshot(win) {
            let lines = ocr(cg)
            state = lines.isEmpty ? (win.sharingDisabled ? captureError(win) : "no_visible_text") :
                (hasSearchBox(lines) ? "ready" : "logged_out_or_not_on_chats_tab")
        } else { state = captureError(win) }
        let version = app.bundleURL.flatMap { Bundle(url:$0)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String } ?? ""
        return ["state": state, "accessibility": AXIsProcessTrusted(), "keyboard_send": AXIsProcessTrusted(),
                "screen_permission": CGPreflightScreenCaptureAccess(), "wechat_version":version,
                "auto_open_supported": version.hasPrefix("4.2.") && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess(),
                "auto_download_supported": version.hasPrefix("4.2.") && AXIsProcessTrusted() && CGPreflightScreenCaptureAccess(),
                "local_confirmation":true]
    }
    let limit = max(1, min(100, payload["limit"] as? Int ?? 30))
    if action == "chats" {
        guard let cg = screenshot(win) else { throw UIProblem(captureError(win)) }
        let lines = ocr(cg)
        guard hasSearchBox(lines) else { throw UIProblem("logged_out_or_not_on_chats_tab") }
        let titles = listRows(lines).compactMap { $0["name"] }
        return ["source":"ui","visible_only":true,"chats":Array(titles.prefix(limit))]
    }
    if action == "read" {
        guard let cg = screenshot(win) else { throw UIProblem(captureError(win)) }
        let lines = ocr(cg), title = headerText(lines)
        guard hasSearchBox(lines), !title.isEmpty else { throw UIProblem("no_open_chat") }
        return ["source": "ui", "chat": title, "messages": Array(visibleMessages(lines).suffix(limit))]
    }
    let raw = payload["chat"] as? String ?? ""
    let chat = raw == "filehelper" ? "文件传输助手" : raw
    guard !chat.isEmpty else { throw UIProblem("ui_requires_chat") }
    if action == "open" || action == "send" {
        guard strictText(chat) == chat, chat.utf16.count <= 256, exactWindowTitle(chat,chat),
              !chat.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else { throw UIProblem("invalid_chat_title") }
    }
    if action == "open" {
        guard Set(payload.keys) == Set(["action","chat"]) else { throw UIProblem("invalid_open_request") }
        return try portableOpen(app,title:chat)
    }
    if action == "history" {
        let pages = min(12, max(1, payload["pages"] as? Int ?? 4))
        let query = payload["query"] as? String ?? ""
        let focus = HistoryFocus()
        defer { focus.restore() }
        try ensureChat(app, win, chat, focus:focus)
        // First page is passive. Additional pages scroll the verified WeChat window only.
        var result = try scanHistory(pages, limit, query, frame: {
            try focus.verify()
            return try checkedFrame(win, chat: chat)
        }, earlier: {
            guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
            try focus.activate(app)
            _ = try checkedFrame(win, chat: chat)
            let point = screenPoint(win, nx: 0.70, nyTop: 0.44)
            try requireFront(app, win, at: point)
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(win.bounds.height * 0.46), wheel2: 0, wheel3: 0)
            else { throw UIProblem("event_unavailable") }
            e.location = point
            try focus.verify()
            e.postToPid(app.processIdentifier)
            wait(450)
        })
        result["chat"] = chat
        return result
    }
    if action == "send_file" { return try sendFileRequest(payload,app:app,win:win,chat:chat,confirm:true) }
    if action == "send", let text = payload["text"] as? String, !text.isEmpty && text.count <= 4000 {
        return try guardedSend(app, win, chat, text, dry: !explicitlyLive(payload), confirm: true)
    }
    throw UIProblem("invalid_portable_request")
}

func cmdPortable() {
    do {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count <= 65536, let payload = try JSONSerialization.jsonObject(with: data) as? Reply
        else { throw UIProblem("invalid_portable_request") }
        out(try portableCommand(payload))
    } catch let e as UIProblem {
        out(["state": e.code, "error": e.code, "sent": false])
    } catch { out(["error": "invalid_portable_request"]) }
}

// This command has no message field, no submit point and no post-send cleanup.
func cmdOpenChat() {
    do {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard data.count <= 4096, let obj = try? JSONSerialization.jsonObject(with:data) as? Reply,
              Set(obj.keys).isSubset(of:["chat","target_token"]),
              obj["target_token"] == nil || obj["target_token"] is String,
              let title = obj["chat"] as? String, strictText(title) == title, !title.isEmpty
        else { throw UIProblem("invalid_open_request") }
        guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
        if try ChatWindow.locate(app,title:title) != nil {
            out(["state":"window_ready", "opened":false, "target_verified":true, "sent":false])
            return
        }
        let opener = try ChatOpener(app,title,token:obj["target_token"] as? String)
        let input = try idleInput()
        let previous = NSWorkspace.shared.frontmostApplication
        defer { if hardwareInput() == input { restoreFront(previous,from:app) } }
        _ = try opener.open(input,previous:previous)
        out(["state":"window_ready", "opened":true, "target_verified":true, "sent":false])
    } catch let e as UIProblem {
        out(["error":e.code, "sent":false])
    } catch { out(["error":"window_not_verified", "sent":false]) }
}

// Receive only the confirmed request on stdin. The original CLI entry also uses
// the guarded path so existing, already-running MCP processes cannot click globally.
func cmdSendRequest(_ request: Reply, cleanup: PendingClose? = nil) {
    do {
        guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
        guard let win = wechatWindows().first else { throw UIProblem("no_window") }
        guard let chat = request["chat"] as? String else { throw UIProblem("invalid_send_request") }
        var result: Reply
        if request["action"] as? String == "send_file" {
            result = try sendFileRequest(request,app:app,win:win,chat:chat,confirm:false,cleanup:cleanup)
        } else {
            guard Set(request.keys).isSubset(of:["text","target_token","chat","dry_run"]),
                  let text = request["text"] as? String,
                  request["target_token"] == nil || request["target_token"] is String
            else { throw UIProblem("invalid_send_request") }
            result = try guardedSend(app, win, chat, text, dry: !explicitlyLive(request),
                                     confirm: false, cleanup: cleanup, token: request["target_token"] as? String)
        }
        if let cleanup = cleanup, result["submitted"] as? Bool == true,
           result["route"] as? String == "window_keyboard" {
            result["window_cleanup"] = cleanup.state
            out(result)
            fflush(stdout)
            if cleanup.state == "awaiting_receipt" {
                out(["window_cleanup": cleanup.awaitReceipt()])
            }
        } else {
            out(result)
        }
    } catch let e as UIProblem {
        out(["result":"failed", "error":e.code, "detail":e.code, "sent":false, "submitted":false])
    } catch {
        out(["result":"failed", "error":"send_aborted", "sent":false, "submitted":false])
    }
}

#if TEST_ATTACHMENTS
do { try attachmentChecks() }
catch let e as UIProblem { print(e.code); exit(1) }
catch { print("offline file test failed"); exit(1) }
#else
// MARK: - arg parsing

let args = CommandLine.arguments
guard args.count >= 2 else { log("usage"); exit(1) }
let cmd = args[1]
if ["open-chat", "send", "send-request", "send-session", "portable"].contains(cmd) { _ = NSApplication.shared }
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// calibrate: 换机器/换微信版本后的标定助手。
// 导出窗口几何、微信版本、DPI 与全窗 OCR 行（带所属布局区标注），
// 对照 L 结构体调整常量后重新编译即可完成适配。
func cmdCalibrate() {
    guard wechatApp() != nil else { out(["error": "wechat_not_running"]); return }
    guard let win = wechatWindows().first else { out(["error": "no_window"]); return }
    guard let cg = screenshot(win) else { out(["error": captureError(win)]); return }
    let lines = ocr(cg).filter { $0.x >= 0.005 && $0.x <= 0.995 && $0.y >= 0.005 && $0.y <= 0.995 }
    let appVer = wechatApp()?.bundleURL.map { url in
        Bundle(url: url)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    } ?? ""
    let scale = Double(cg.width) / Double(win.bounds.width)
    let zoneOf: (Line) -> [String] = { l in
        var z: [String] = []
        if L.searchZoneX.contains(l.x) && L.searchZoneY.contains(l.y) { z.append("searchBox") }
        if L.listZoneX.contains(l.x) && L.listZoneY.contains(l.y) { z.append("list") }
        if L.headerZoneX.contains(l.x) && L.headerZoneY.contains(l.y) { z.append("header") }
        if L.msgZoneX.contains(l.x) && L.echoZoneY.contains(l.y) { z.append("msg") }
        if L.msgZoneX.contains(l.x) && L.inputZoneY.contains(l.y) { z.append("input") }
        return z
    }
    out([
        "wechat_version": appVer,
        "window": ["x": win.bounds.origin.x, "y": win.bounds.origin.y,
                   "width": win.bounds.width, "height": win.bounds.height],
        "screenshot": ["width": cg.width, "height": cg.height],
        "scale": scale,
        "const": ["searchBox": ["x": L.searchBox.x, "yTop": L.searchBox.yTop],
                  "inputBox": ["x": L.inputBox.x, "yTop": L.inputBox.yTop],
                  "headerZoneX": [L.headerZoneX.lowerBound, L.headerZoneX.upperBound],
                  "echoZoneY": [L.echoZoneY.lowerBound, L.echoZoneY.upperBound],
                  "inputZoneY": [L.inputZoneY.lowerBound, L.inputZoneY.upperBound]],
        "lines": lines.sorted { $0.y > $1.y }.map {
            ["text": $0.text, "x": $0.x, "y": $0.y, "w": $0.w, "h": $0.h,
             "zones": zoneOf($0)] }
    ])
}

switch cmd {
case "mcp":
    guard args.count == 2 else { exit(2) }
    MacMCP.serve()
case "mac-check", "mac-config-check":
    exit(MacMCP.check(Array(args.dropFirst())) ? 0 : 1)
case "mac-config":
    guard args.count == 3 else { exit(2) }
    MacMCP.configs(args[2])
case "portable":
    cmdPortable()
case "status":
    cmdStatus()
case "calibrate":
    cmdCalibrate()
case "chats":
    cmdChats()
case "read":
    cmdRead(chat: opt("--chat"), limit: Int(opt("--limit") ?? "20") ?? 20)
case "send":
    guard let chat = opt("--chat"), let text = opt("--text") else {
        out(["result": "failed", "detail": "missing --chat or --text"]); break
    }
    cmdSendRequest(["chat":chat, "text":text, "dry_run":args.contains("--dry-run")])
case "open-chat":
    cmdOpenChat()
case "send-session":
    guard let line = readLine(), line.utf8.count <= 65536,
          let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Reply
    else { out(["error":"invalid_send_request", "submitted":false]); break }
    cmdSendRequest(request, cleanup: PendingClose())
case "send-request":
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard data.count <= 65536, let request = try? JSONSerialization.jsonObject(with:data) as? Reply
    else { out(["error":"invalid_send_request", "submitted":false]); break }
    cmdSendRequest(request)
default:
    out(["error": "unknown command \(cmd)"])
}
#endif
