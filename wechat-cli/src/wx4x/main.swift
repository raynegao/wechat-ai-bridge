// wechat-cli4x — WeChat 4.x (中文 UI) driver via screenshot + OCR + CGEvent.
// Adapted from OliviaY1/wechat-cli for WeChat 4.2.x which exposes no AX tree.
// Usage:
//   wechat-cli4x status
//   wechat-cli4x chats
//   wechat-cli4x read [--chat <name>] [--limit N]
//   wechat-cli4x send --chat <name> --text <text> [--request-id ID]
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
    static let searchClear = Point(x: 0.32, yTop: 0.045)    // 搜索框内 × 按钮
    static let titleBar = Point(x: 0.55, yTop: 0.012)       // 标题栏（激活窗口用）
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
    static let fuzzyHeader = 0.5
    static let fuzzyRow = 0.45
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
func click(_ win: Win, nx: Double, nyTop: Double) {
    let p = screenPoint(win, nx: nx, nyTop: nyTop)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    wait(60)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
    let d = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
    d?.flags = flags
    d?.post(tap: .cghidEventTap)
    wait(40)
    let u = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    u?.flags = flags
    u?.post(tap: .cghidEventTap)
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
    func set(_ s: String) { pb.clearContents(); pb.setString(s, forType: .string) }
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
func bigrams(_ s: String) -> Set<String> {
    let a = Array(s)
    var set = Set<String>()
    guard a.count >= 2 else { return set }
    for i in 0..<(a.count - 1) { set.insert(String(a[i...i + 1])) }
    return set
}
func fuzzy(_ a: String, _ b: String) -> Double {
    let A = bigrams(a), B = bigrams(b)
    guard !A.isEmpty, !B.isEmpty else { return 0 }
    return Double(A.intersection(B).count) / Double(A.union(B).count)
}

// right panel header (open chat title), y near top
func headerText(_ lines: [Line]) -> String {
    lines.filter { L.headerZoneX.contains($0.x) && L.headerZoneY.contains($0.y) }
        .sorted { $0.x < $1.x }
        .map(\.text)
        .joined(separator: " ")
}
func headerMatches(_ header: String, _ name: String) -> Bool {
    let a = header.replacingOccurrences(of: " ", with: "")
    let b = name.replacingOccurrences(of: " ", with: "")
    guard !a.isEmpty else { return false }
    if a.contains(b) || b.hasPrefix(String(a.prefix(min(6, a.count)))) { return true }
    return fuzzy(a, b) >= L.fuzzyHeader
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

// search box region text (top-left box, bottom-origin y ~0.90-1.0)
func searchBoxText(_ lines: [Line]) -> String {
    lines.filter { L.searchZoneX.contains($0.x) && L.searchZoneY.contains($0.y) }
        .sorted { $0.x < $1.x }
        .map(\.text)
        .joined(separator: " ")
}

// search result row matching a chat name — removed after 2026-12-02 17:54:52
// incident: clicking rows in the list is unsafe (can hit a real chat row).
// openChat now relies on Enter auto-opening the first search result and
// aborts on header mismatch instead.

// sent-message verification: echo in message area AND input box cleared
// input box bottom-origin y ~0.14-0.20 (y-top ~0.80-0.86); message area above it
// (sent message text observed as low as bottom-origin y=0.25)
func messageArea(_ lines: [Line], _ text: String) -> (echo: Bool, inputCleared: Bool) {
    let tail = String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(6))
    var echo = false
    var inputCleared = true
    for l in lines {
        guard L.msgZoneX.contains(l.x) else { continue }
        if L.echoZoneY.contains(l.y) && l.text.contains(tail) { echo = true }
        if L.inputZoneY.contains(l.y) && l.text.contains(tail) { inputCleared = false }
    }
    return (echo, inputCleared)
}

// input box region: bottom-origin y in [0.10, 0.22]
func inputAreaText(_ lines: [Line]) -> String {
    lines.filter { L.msgZoneX.contains($0.x) && L.inputZoneY.contains($0.y) }
        .sorted { $0.y > $1.y }
        .map(\.text)
        .joined(separator: " ")
}

// MARK: - flows

// Ensure the left panel shows the normal chat list (search box empty).
// After the search-Enter navigation the left panel stays on the results page;
// this restores it. Best-effort: verify via OCR, at most two attempts.
func normalizeToList(_ win: Win) {
    func searchBoxEmpty(_ lines: [Line]) -> Bool {
        lines.contains { $0.text.contains("搜索") && $0.x < 0.40 && $0.y > 0.90 }
    }
    for attempt in 1...2 {
        if let cg = screenshot(win), searchBoxEmpty(ocr(cg)) { return }
        if attempt == 1 {
            click(win, nx: L.searchBox.x, nyTop: L.searchBox.yTop)
            wait(250)
            key(0, flags: .maskCommand)
            wait(120)
            key(51)
            wait(200)
            key(53)  // Esc
            wait(600)
        } else {
            // try the clear (×) button at the right edge of the search box
            click(win, nx: L.searchClear.x, nyTop: L.searchClear.yTop)
            wait(600)
        }
    }
}

func openChat(_ win: Win, name: String) -> [String: Any]? {
    // nil = ok; non-nil = failure
    // already open?
    if let cg = screenshot(win) {
        let lines = ocr(cg)
        if headerMatches(headerText(lines), name) { return nil }
        guard hasSearchBox(lines) else { return ["error": "logged_out_or_not_on_chats_tab"] }
    } else {
        return ["error": "screenshot_failed"]
    }
    // click search box, select-all, paste name
    click(win, nx: L.searchBox.x, nyTop: L.searchBox.yTop)
    wait(250)
    key(0, flags: .maskCommand)  // Cmd+A
    wait(120)
    let clip = Clip()
    clip.save()
    clip.set(name)
    key(9, flags: .maskCommand)  // Cmd+V
    wait(500)
    // VERIFY the paste landed in the SEARCH BOX before pressing Enter.
    // Without this check a stolen focus turns paste+Enter into a real message
    // sent to whatever chat input had focus (2026-12-02 17:54:52 incident).
    var focusOK = false
    if let cgv = screenshot(win) {
        let box = searchBoxText(ocr(cgv))
        focusOK = box.contains(name) || (name.contains(box) && box.count >= 2) || fuzzy(box, name) >= L.fuzzyHeader
        if !focusOK {
            // remove our paste residue from wherever it landed, then abort safely
            key(0, flags: .maskCommand)
            wait(100)
            key(51)  // Delete
            wait(100)
            key(53)  // Esc — do NOT press Enter
            clip.restore()
            return ["error": "search_box_focus_lost", "search_box": box]
        }
    } else {
        clip.restore()
        key(53)
        return ["error": "screenshot_failed"]
    }
    key(36)  // Enter -> opens the first result in the right panel
    wait(1600)
    clip.restore()
    guard let cg2 = screenshot(win) else { return ["error": "screenshot_failed"] }
    let lines2 = ocr(cg2)
    if headerMatches(headerText(lines2), name) { return nil }
    // do NOT click rows in the list (could hit a real chat row); abort safely
    key(53)  // Esc to close search
    return ["error": "header_verify_failed", "header": headerText(lines2)]
}

// MARK: - commands

func cmdStatus() {
    if args.contains("--debug-ocr") {
        guard let win = wechatWindows().first, let cg = screenshot(win) else {
            out(["error": "no_window_or_screenshot_failed"]); return
        }
        if let i = args.firstIndex(of: "--debug-ocr"), i + 1 < args.count {
            // search-flow probe: click box, paste name, dump what the dropdown shows
            let name = args[i + 1]
            click(win, nx: L.searchBox.x, nyTop: L.searchBox.yTop)
            wait(250)
            key(0, flags: .maskCommand)
            wait(120)
            let clip = Clip()
            clip.save()
            clip.set(name)
            key(9, flags: .maskCommand)
            wait(500)
            if args.contains("--enter") { key(36); wait(1600) } else { wait(1600) }
            clip.restore()
            if let cg2 = screenshot(win) {
                let lines = ocr(cg2).filter { $0.x >= 0.02 && $0.x <= 0.995 && $0.y >= 0.005 && $0.y <= 0.995 }
                    .sorted { $0.y > $1.y }
                out(["lines": lines.map { ["text": $0.text, "x": $0.x, "y": $0.y, "w": $0.w, "h": $0.h] }])
                key(53)
            } else { out(["error": "screenshot_failed"]) }
            return
        }
        let lines = ocr(cg).filter { $0.x >= 0.02 && $0.x <= 0.995 && $0.y >= 0.005 && $0.y <= 0.995 }
            .sorted { $0.y > $1.y }
        out(["lines": lines.map { ["text": $0.text, "x": $0.x, "y": $0.y, "w": $0.w, "h": $0.h] }])
        return
    }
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
    out(["state": state, "wechat_running": true,
         "window": ["x": win.bounds.origin.x, "y": win.bounds.origin.y,
                    "width": win.bounds.width, "height": win.bounds.height]])
}

func cmdChats() {
    guard wechatApp() != nil else { out(["error": "wechat_not_running"]); return }
    guard let win = wechatWindows().first else { out(["error": "no_window"]); return }
    normalizeToList(win)
    guard let cg = screenshot(win) else { out(["error": "screenshot_failed"]); return }
    let lines = ocr(cg)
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
    if let c = chat {
        if let err = openChat(win, name: c) { out(err); return }
    }
    // Read the title and messages from the same frame, even if the user switches chats.
    guard let cg = screenshot(win) else { out(["error": captureError(win)]); return }
    let lines = ocr(cg)
    guard !lines.isEmpty else {
        out(["error": win.sharingDisabled ? captureError(win) : "no_visible_text"]); return
    }
    let header = headerText(lines)
    guard !header.isEmpty else { out(["error": "no_open_chat"]); return }
    if let c = chat, !headerMatches(header, c) {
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

func cmdSend(chat: String, text: String, requestId: String?) {
    guard wechatApp() != nil else { out(["result": "failed", "detail": "wechat_not_running"]); return }
    guard let win = wechatWindows().first else { out(["result": "failed", "detail": "no_window"]); return }
    let prevFront = NSWorkspace.shared.frontmostApplication
    wechatApp()?.activate(options: [.activateAllWindows])
    wait(500)
    // tap title bar once to make sure the window is in front (harmless click)
    click(win, nx: L.titleBar.x, nyTop: L.titleBar.yTop)
    wait(300)
    if let err = openChat(win, name: chat) {
        prevFront?.activate()
        out(["result": "failed", "detail": err["error"] as? String ?? "open_failed", "request_id": requestId ?? ""])
        return
    }
    // click input box (WeChat 4.2.1: input area sits ABOVE the bottom icon bar)
    click(win, nx: L.inputBox.x, nyTop: L.inputBox.yTop)
    wait(300)
    let clip = Clip()
    clip.save()
    clip.set(text)
    key(9, flags: .maskCommand)  // Cmd+V
    wait(350)
    // verify the text actually landed in the input box before sending
    let tail = String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(6))
    var pastedOK = false
    if let cgV = screenshot(win) {
        pastedOK = inputAreaText(ocr(cgV)).contains(tail) ||
            inputAreaText(ocr(cgV)).replacingOccurrences(of: " ", with: "").contains(tail.replacingOccurrences(of: " ", with: ""))
    }
    if args.contains("--dry-run") {
        if let cg = screenshot(win) {
            let lines = ocr(cg).filter { $0.x >= L.msgZoneX.lowerBound && $0.y >= L.readZoneY.lowerBound && $0.y <= 0.28 }
                .sorted { $0.y > $1.y }
            out(["dry_run": true, "pasted": pastedOK,
                 "lines": lines.map { ["text": $0.text, "x": $0.x, "y": $0.y] }])
        } else { out(["dry_run": true, "error": "screenshot_failed"]) }
        // clear input box so nothing is left behind
        key(0, flags: .maskCommand)
        wait(120)
        key(51)
        wait(200)
        clip.restore()
        prevFront?.activate()
        return
    }
    guard pastedOK else {
        // do NOT send: clear whatever landed, restore, fail
        key(0, flags: .maskCommand)
        wait(120)
        key(51)
        wait(200)
        clip.restore()
        prevFront?.activate()
        out(["result": "failed", "detail": "input_paste_failed", "request_id": requestId ?? ""])
        return
    }
    key(36)  // Return sends
    wait(1100)
    clip.restore()
    var result = "unknown"
    var detail = "echo_not_verified"
    if let cg = screenshot(win) {
        let lines = ocr(cg)
        let (echo, cleared) = messageArea(lines, text)
        if echo && cleared { result = "local_echo_confirmed"; detail = "" }
        else if echo { detail = "echo_seen_input_not_cleared" }
        else { result = "failed"; detail = "no_echo" }
    }
    prevFront?.activate()
    out(["result": result, "detail": detail, "request_id": requestId ?? ""])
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
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    else { throw UIProblem("event_unavailable") }
    for e in [down, up] {
        e.flags = flags
        e.postToPid(app.processIdentifier)
    }
}

func targetClick(_ app: NSRunningApplication, _ win: Win, _ point: CGPoint) throws {
    try requireFront(app, win, at: point)
    guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point,
                             mouseButton: .left), let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                             mouseCursorPosition: point, mouseButton: .left) else { throw UIProblem("event_unavailable") }
    // Route pointer events through WindowServer for window-local hit testing.
    down.post(tap: .cghidEventTap); wait(45); up.post(tap: .cghidEventTap)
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

func portableSend(_ app: NSRunningApplication, _ win: Win, _ chat: String,
                  _ text: String, dry: Bool) throws -> Reply {
    func usable() throws -> [Line] {
        let lines = try checkedFrame(win, chat: chat)
        guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
        guard inputAreaText(lines).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UIProblem("existing_draft")
        }
        return lines
    }
    try ensureChat(app, win, chat, maySelect: !dry)
    _ = try usable()
    if dry { return ["state": "preflight_ready", "dry_run": true, "sent": false] }
    guard approveSend(chat, text) else { return ["state": "cancelled", "sent": false] }
    try bringFront(app)
    let before = try usable()
    let point = screenPoint(win, nx: L.inputBox.x, nyTop: L.inputBox.yTop)
    try targetClick(app, win, point)
    wait(200)
    _ = try usable()
    // If focus or OCR fails after paste, leave the draft for inspection. Never select-all/delete it.
    let clip = Clip()
    clip.save(); clip.set(text)
    let version = NSPasteboard.general.changeCount
    defer { if NSPasteboard.general.changeCount == version { clip.restore() } }
    try targetKey(app, win, 9, .maskCommand)
    wait(350)
    let pasted = try checkedFrame(win, chat: chat)
    guard inputAreaText(pasted).precomposedStringWithCanonicalMapping == text.precomposedStringWithCanonicalMapping
    else { throw UIProblem("draft_not_verified") }
    try targetKey(app, win, 36)
    wait(850)
    // After Return the outcome may be unknown. No retry, even on loss of focus or capture failure.
    let oldCount = visibleMessages(before).filter { $0["text"] == text }.count
    if let after = try? checkedFrame(win, chat: chat), inputAreaText(after).isEmpty,
       visibleMessages(after).filter({ $0["text"] == text }).count > oldCount {
        return ["state": "local_echo_confirmed", "sent": true, "delivery_verified": false]
    }
    return ["state": "send_outcome_unknown", "sent": NSNull(), "retry": false]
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
        return ["state": state, "accessibility": AXIsProcessTrusted()]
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
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point,
                                     mouseButton: .left) else { throw UIProblem("event_unavailable") }
            move.post(tap: .cghidEventTap); wait(60)
            try requireFront(app, win, at: point)
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(win.bounds.height * 0.46), wheel2: 0, wheel3: 0)
            else { throw UIProblem("event_unavailable") }
            e.location = point
            e.post(tap: .cghidEventTap)
            wait(450)
        })
        result["chat"] = chat
        return result
    }
    if action == "send", let text = payload["text"] as? String, !text.isEmpty && text.count <= 4000 {
        return try portableSend(app, win, chat, text, dry: payload["dry_run"] as? Bool ?? true)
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

// MARK: - arg parsing

let args = CommandLine.arguments
guard args.count >= 2 else { log("usage"); exit(1) }
let cmd = args[1]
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
    guard let cg = screenshot(win) else { out(["error": "screenshot_failed"]); return }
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
    cmdSend(chat: chat, text: text, requestId: opt("--request-id"))
default:
    out(["error": "unknown command \(cmd)"])
}
