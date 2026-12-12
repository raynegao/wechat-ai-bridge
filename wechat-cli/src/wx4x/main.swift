// wechat-cli4x — WeChat 4.x (中文 UI) driver via screenshot + OCR + CGEvent.
// Adapted from OliviaY1/wechat-cli for WeChat 4.2.x with limited accessibility support.
// Usage:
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
    private let pb = NSPasteboard.general
    private var saved: [NSPasteboardItem] = []
    func save() {
        saved = (pb.pasteboardItems ?? []).map { item in
            let ni = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { ni.setData(d, forType: t) } }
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
    if let c = chat, let app = wechatApp() {
        do { try ensureChat(app, win, c, maySelect: true) }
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

// Use a unique, visible conversation row only. Never press Return in global search.
func ensureChat(_ app: NSRunningApplication, _ win: Win, _ chat: String, maySelect: Bool) throws {
    do { _ = try checkedFrame(win, chat: chat); return }
    catch let problem as UIProblem {
        if problem.code != "open_exact_chat" || !maySelect { throw problem }
    }
    guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
    try bringFront(app)
    guard let fresh = wechatWindows().first, fresh.id == win.id, fresh.bounds == win.bounds,
          let cg = screenshot(win) else { throw UIProblem("window_changed") }
    let lines = ocr(cg)
    let target = strictText(chat)
    guard hasSearchBox(lines), listRows(lines).filter({ strictText($0["name"] ?? "") == target }).count == 1
    else { throw UIProblem("open_exact_chat") }
    let matching = lines.filter { L.listZoneX.contains($0.x) && $0.x < L.timeMinX &&
        L.listZoneY.contains($0.y) && strictText($0.text) == target }
    guard matching.count == 1, let row = matching.first else { throw UIProblem("open_exact_chat") }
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

func approveSend(_ chat: String, _ text: String) -> Bool {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "发送一条微信消息？"
    alert.informativeText = "请核对当前会话为「" + chat + "」，输入框没有附件或旧草稿。正文如下。"
    let scroller = NSScrollView(frame: NSRect(x: 0, y: 0, width: 390, height: 130))
    let view = NSTextView(frame: scroller.bounds)
    view.isEditable = false
    view.string = text
    view.autoresizingMask = [.width]
    scroller.hasVerticalScroller = true
    scroller.documentView = view
    alert.accessoryView = scroller
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "发送").keyEquivalent = ""
    let timer = Timer(timeInterval: 35, repeats: false) { _ in NSApp.abortModal() }
    RunLoop.main.add(timer, forMode: .common)
    defer { timer.invalidate(); alert.window.orderOut(nil) }
    return alert.runModal() == .alertSecondButtonReturn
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

struct ChatWindow {
    let app: NSRunningApplication
    let owner: AXUIElement
    let window: AXUIElement
    let id: CGWindowID
    let title: String

    static func locate(_ app: NSRunningApplication, title: String) throws -> ChatWindow? {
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

    func verify(_ input: [UInt32]) throws {
        guard app.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let focused = axValue(owner, "AXFocusedWindow"), CFEqual(focused, window),
              let main = axValue(owner, "AXMainWindow"), CFEqual(main, window),
              exactWindowTitle(axText(window, "AXTitle"), title),
              Self.matchingIDs(app, title) == [id],
              (axValue(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty
        else { throw UIProblem("window_changed") }
        guard hardwareInput() == input else { throw UIProblem("user_input_detected") }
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
    if let previous = previous, !previous.isTerminated, previous != app, app.isActive {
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
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) > 0.45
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
                return cancelled ? "user_active" : closeOriginal(chat)
            }
            if ready < 0 && errno != EINTR { return "not_confirmed" }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        } while Date() < deadline
        return "not_confirmed"
    }
}

func keyboardSend(_ target: ChatWindow, text: String, input: [UInt32], cleanup: PendingClose?) throws -> Reply {
    let app = target.app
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
        if #available(macOS 14.0, *) { NSApplication.shared.yieldActivation(to: app) }
        _ = app.activate(options: [])
        let deadline = Date(timeIntervalSinceNow: 1.0)
        while !app.isActive && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }
    }
    guard app.isActive, hardwareInput() == input else { throw UIProblem("wechat_not_frontmost") }
    if let current = axValue(target.owner, "AXFocusedWindow"), !CFEqual(current, target.window) {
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
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.20))
    try target.verify(input)
    let actions = try target.editorActions()
    guard try enabled(actions, "A") else { throw UIProblem("editor_unavailable") }
    try target.key(0, input, .maskCommand)  // select all, no deletion
    wait(120)
    let occupied = try enabled(actions, "C") || enabled(actions, "X")
    try target.key(124, input)  // collapse selection before inserting anything
    guard !occupied else { throw UIProblem("existing_draft") }

    let board = NSPasteboard.general
    let originalVersion = board.changeCount
    let clip = Clip()
    clip.save()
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

// No send path clicks a point, moves the pointer, or searches an unknown chat.
func guardedSend(_ app: NSRunningApplication, _ win: Win, _ chat: String,
                 _ text: String, dry: Bool, confirm: Bool, cleanup: PendingClose? = nil) throws -> Reply {
    guard !strictText(chat).isEmpty, !strictText(text).isEmpty, text.count <= 4000,
          !text.contains("\0") else { throw UIProblem("invalid_send_request") }
    var previous = NSWorkspace.shared.frontmostApplication
    var focusStamp: [UInt32]?
    func prepareFocus() throws -> [UInt32] {
        let input = try idleInput()
        if !confirm { previous = NSWorkspace.shared.frontmostApplication }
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
        if confirm && !approveSend(chat, text) { return ["state":"cancelled", "sent":false] }
        return try keyboardSend(target, text: text, input: prepareFocus(), cleanup: cleanup)
    }
    // Main-window fallback is restricted to the already open, exactly matched chat.
    // It may be unavailable on versions of WeChat which suppress screen sharing.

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
    clip.save()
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

func portableCommand(_ payload: Reply) throws -> Reply {
    let action = payload["action"] as? String ?? ""
    guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
    guard let win = wechatWindows().first else { throw UIProblem("no_window") }
    if action == "status" {
        let state: String
        if let cg = screenshot(win) {
            let lines = ocr(cg)
            state = lines.isEmpty ? (win.sharingDisabled ? captureError(win) : "no_visible_text") :
                (hasSearchBox(lines) ? "ready" : "logged_out_or_not_on_chats_tab")
        } else { state = captureError(win) }
        return ["state": state, "accessibility": AXIsProcessTrusted(), "keyboard_send": AXIsProcessTrusted()]
    }
    let limit = max(1, min(100, payload["limit"] as? Int ?? 30))
    if action == "read" {
        guard let cg = screenshot(win) else { throw UIProblem(captureError(win)) }
        let lines = ocr(cg), title = headerText(lines)
        guard hasSearchBox(lines), !title.isEmpty else { throw UIProblem("no_open_chat") }
        return ["source": "ui", "chat": title, "messages": Array(visibleMessages(lines).suffix(limit))]
    }
    let chat = payload["chat"] as? String ?? ""
    guard !chat.isEmpty else { throw UIProblem("ui_requires_chat") }
    if action == "history" {
        let pages = min(12, max(1, payload["pages"] as? Int ?? 4))
        let query = payload["query"] as? String ?? ""
        try ensureChat(app, win, chat, maySelect: true)
        // First page is passive. Additional pages scroll the verified WeChat window only.
        var begun = false
        var result = try scanHistory(pages, limit, query, frame: { try checkedFrame(win, chat: chat) }, earlier: {
            guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
            if !begun { try bringFront(app); begun = true }
            _ = try checkedFrame(win, chat: chat)
            let point = screenPoint(win, nx: 0.70, nyTop: 0.44)
            try requireFront(app, win, at: point)
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(win.bounds.height * 0.46), wheel2: 0, wheel3: 0)
            else { throw UIProblem("event_unavailable") }
            e.location = point
            e.postToPid(app.processIdentifier)
            wait(450)
        })
        result["chat"] = chat
        return result
    }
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

// Receive only the confirmed request on stdin. The original CLI entry also uses
// the guarded path so existing, already-running MCP processes cannot click globally.
func cmdSendRequest(_ request: Reply, cleanup: PendingClose? = nil) {
    do {
        guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
        guard let win = wechatWindows().first else { throw UIProblem("no_window") }
        guard let chat = request["chat"] as? String, let text = request["text"] as? String
        else { throw UIProblem("invalid_send_request") }
        var result = try guardedSend(app, win, chat, text, dry: !explicitlyLive(request),
                                     confirm: false, cleanup: cleanup)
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

// MARK: - arg parsing

let args = CommandLine.arguments
guard args.count >= 2 else { log("usage"); exit(1) }
let cmd = args[1]
if ["send", "send-request", "send-session", "portable"].contains(cmd) { _ = NSApplication.shared }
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
