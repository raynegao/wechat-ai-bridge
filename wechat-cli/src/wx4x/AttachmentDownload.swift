// Use the official Chat Files window, never a message bubble, external URL or file preview.
import AppKit
import CoreGraphics
import ScreenCaptureKit

final class AttachmentDownload {
    private let app, previous: NSRunningApplication
    private let input: [UInt32]
    private let motion: UInt32
    private let client = getppid()
    private let started = ProcessInfo.processInfo.systemUptime
    private var front: NSRunningApplication
    private var primary: ChatOpener?
    private var window: ChatWindow?
    private var pane: ChatSurface?
    private var menu: ChatSurface?
    private var owned = false
    private var requested = false
    private var activation: Date?
    private var activeMS = 0

    private init(_ app: NSRunningApplication) throws {
        self.app = app
        guard AXIsProcessTrusted() else { throw UIProblem("accessibility_missing") }
        guard CGPreflightScreenCaptureAccess() else { throw UIProblem("screen_permission_missing") }
        guard !app.isHidden, let url = app.bundleURL,
              let version = Bundle(url:url)?.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String,
              version.hasPrefix("4.2.") else { throw UIProblem("file_window_layout_unknown") }
        // First Vision request may initialize models. Do this before borrowing focus.
        try Self.prepareVision()
        input = try idleInput()
        guard CGEventSource.secondsSinceLastEventType(.hidSystemState,eventType:.mouseMoved) > 0.9,
              let current = NSWorkspace.shared.frontmostApplication else { throw UIProblem("user_input_detected") }
        motion = CGEventSource.counterForEventType(.hidSystemState,eventType:.mouseMoved)
        previous = current
        front = current
    }

    static func prepareVision() throws {
        // A blank image can leave the text recognizer uninitialized on a cold Mac.
        // Confirm a real synthetic label before showing anything to the user.
        guard let bitmap = CGContext(data:nil,width:400,height:100,bitsPerComponent:8,bytesPerRow:0,
                                      space:CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw UIProblem("file_ocr_unavailable") }
        bitmap.setFillColor(NSColor.white.cgColor)
        bitmap.fill(CGRect(x:0,y:0,width:400,height:100))
        let label = NSAttributedString(string:"聊天文件 2468",attributes:[
            .font:NSFont.systemFont(ofSize:38), .foregroundColor:NSColor.black
        ])
        bitmap.textPosition = CGPoint(x:25,y:34)
        CTLineDraw(CTLineCreateWithAttributedString(label),bitmap)
        guard let image = bitmap.makeImage() else { throw UIProblem("file_ocr_unavailable") }
        // A system OCR cold start can answer the first request and reject
        // subsequent frames. Check two frames before activating any window.
        for _ in 0..<2 {
            guard ocr(image).contains(where:{ $0.text.contains("2468") })
            else { throw UIProblem("file_ocr_unavailable") }
        }
    }

    private func check() throws {
        RunLoop.main.run(until:Date(timeIntervalSinceNow:0.003))
        guard client > 1, getppid() == client, ProcessInfo.processInfo.systemUptime - started < 55
        else { throw UIProblem("download_cancelled") }
        guard hardwareInput() == input,
              motion == CGEventSource.counterForEventType(.hidSystemState,eventType:.mouseMoved)
        else { throw UIProblem("user_input_detected") }
        // Some builds activate themselves for a contextual menu. Record and
        // return that focus as well, only while the same input stamp is valid.
        if window != nil && previous != app && front == previous && app.isActive &&
            NSWorkspace.shared.frontmostApplication == app {
            front = app
            activation = Date()
        }
        guard !app.isTerminated, !front.isTerminated, NSWorkspace.shared.frontmostApplication == front,
              app.isActive == (front == app), !app.isHidden else { throw UIProblem("window_changed") }
    }

    private func releaseFocus() {
        guard let start = activation else { return }
        if hardwareInput() == input { restoreFront(previous,from:app) }
        let limit = Date(timeIntervalSinceNow:0.65)
        while NSWorkspace.shared.frontmostApplication == app && Date() < limit && hardwareInput() == input {
            RunLoop.main.run(until:Date(timeIntervalSinceNow:0.016))
        }
        activeMS += Int(-start.timeIntervalSinceNow*1000)
        activation = nil
        front = previous
    }

    private func surfaces() throws -> [ChatSurface] {
        try check()
        let windows = try ChatSurface.windows(app)
        guard !windows.contains(where:{ $0.layer != 0 && $0.layer != 21 })
        else { throw UIProblem("file_window_busy") }
        return windows
    }

    private func verify(_ surface: ChatSurface, popup: Bool = false) throws {
        let windows = try surfaces()
        guard windows.contains(surface), windows.filter({$0.layer == 21}) == (popup ? [surface] : [])
        else { throw UIProblem("window_changed") }
        if popup {
            guard let opener = primary, windows.contains(opener.surface),
                  let main = axValue(opener.owner,"AXMainWindow"), CFEqual(main,window?.window ?? opener.main),
                  let focused = axValue(opener.owner,"AXFocusedWindow"),
                  let list = axValue(opener.owner,"AXWindows") as? [AXUIElement] else {
                throw UIProblem("window_changed")
            }
            // WeChat makes the popup the focused AXDialog while keeping its owner main.
            let dialogs = list.filter { axText($0,"AXSubrole") != "AXStandardWindow" }
            guard (dialogs.count == 1 && axText(dialogs[0],"AXSubrole") == "AXDialog" &&
                   axText(dialogs[0],"AXTitle").isEmpty && CFEqual(focused,dialogs[0])) ||
                  (dialogs.count == 1 && window != nil && axText(dialogs[0],"AXSubrole") == "AXSystemDialog" &&
                   axText(dialogs[0],"AXTitle").isEmpty && CFEqual(focused,main)) ||
                  (dialogs.isEmpty && CFEqual(focused,main)) else { throw UIProblem("window_changed") }
        }
        if let chat = window, let pane = pane {
            guard windows.contains(pane), chat.id == pane.id, pane.title == "聊天文件",
                  axValue(chat.window,"AXModal") as? Bool != true,
                  axValue(chat.window,"AXMinimized") as? Bool == false,
                  axValue(chat.window,"AXFullScreen") as? Bool != true else { throw UIProblem("window_changed") }
            if popup {
                guard let current = try ChatWindow.locate(app,title:"聊天文件",files:true),
                      current.id == chat.id, CFEqual(current.window,chat.window),
                      (axValue(chat.window,"AXSheets") as? [AXUIElement] ?? []).isEmpty
                else { throw UIProblem("window_changed") }
            } else { try chat.verifyIdentity(input,front:front) }
        }
    }

    private func layout(_ surface: ChatSurface, popup: Bool = false) throws -> DownloadLayout {
        try verify(surface,popup:popup)
        // Require an explicit sharing grant for this exact layer and process. Never
        // ask the capture helper for pixels from WeChat's protected main window.
        let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow,surface.id) as? [[String:Any]]
        guard let row = rows?.first, row[kCGWindowNumber as String] as? CGWindowID == surface.id,
              row[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier,
              row[kCGWindowLayer as String] as? Int == surface.layer,
              [1,2].contains(row[kCGWindowSharingState as String] as? Int ?? 0)
        else { throw UIProblem("window_capture_blocked") }
        let captured: CGImage?
        if #available(macOS 14.0, *) {
            captured = FileScreenshot().capture(surface,pid:app.processIdentifier)
        } else {
            captured = screenshot(Win(id:surface.id,bounds:surface.frame,sharingDisabled:false))
        }
        guard let image = captured,
              abs(Double(image.width)*surface.frame.height/Double(image.height)-surface.frame.width) < 3
        else { throw UIProblem("window_capture_blocked") }
        let result = DownloadLayout(ocr(image),in:surface.frame)
        try verify(surface,popup:popup)
        return result
    }

    // Right-clicks can only target the verified file pane. Left-clicks here can
    // only hit an OCR-verified row in a new menu on layer 21. No pointer warps.
    private func post(_ surface: ChatSurface, point: CGPoint, context: Bool) throws {
        guard (context ? surface == pane && surface.layer == 0 : surface == menu && surface.layer == 21),
              CGRect(origin:.zero,size:surface.frame.size).insetBy(dx:8,dy:8).contains(point)
        else { throw UIProblem("window_changed") }
        let location = NSPoint(x:point.x,y:CGFloat(CGDisplayPixelsHigh(CGMainDisplayID()))-point.y)
        let kinds: [NSEvent.EventType] = context ? [.rightMouseDown,.rightMouseUp] : [.leftMouseDown,.leftMouseUp]
        let events: [CGEvent] = try kinds.map { kind in
            guard let native = NSEvent.mouseEvent(with:kind, location:location, modifierFlags:[],
                      timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:Int(surface.id),
                      context:nil, eventNumber:1, clickCount:1, pressure:kind == kinds[0] ? 1 : 0),
                  native.windowNumber == Int(surface.id), let event = native.cgEvent, event.location == point
            else { throw UIProblem("event_unavailable") }
            return event
        }
        try verify(surface,popup:!context)
        if !context && window != nil {
            guard !requested else { throw UIProblem("download_unverified") }
            requested = true
        }
        events[0].postToPid(app.processIdentifier)
        wait(20)
        events[1].postToPid(app.processIdentifier)
    }

    private func readMenu(_ kind: DownloadLayout.Menu, anchor: CGPoint) throws -> (ChatSurface,CGPoint) {
        let until = Date(timeIntervalSinceNow:0.85)
        repeat {
            let menus = try surfaces().filter { $0.layer == 21 }
            if menus.isEmpty { wait(24); continue }
            guard menus.count == 1, let popup = menus.first, popup.title.isEmpty,
                  abs(popup.frame.minX-anchor.x) <= 45,
                  (kind == .files ? abs(popup.frame.maxY-anchor.y) : abs(popup.frame.minY-anchor.y)) <= 48
            else { throw UIProblem("file_menu_unverified") }
            menu = popup
            wait(75)
            let first = try layout(popup,popup:true)
            do { return (popup,try first.command(kind)) }
            catch let e as UIProblem where e.code == "file_menu_unverified" || e.code == "download_menu_unverified" {
                // Animation may expose a blank first frame. Read again, never click again.
                wait(90)
                return (popup,try layout(popup,popup:true).command(kind))
            }
        } while Date() < until
        throw UIProblem("file_menu_unverified")
    }

    private func open() throws -> ChatSurface {
        let opener = try ChatOpener(app,"文件定位",token:nil,portable:true)
        primary = opener
        let before = try surfaces()
        let title = "聊天文件"
        guard let original = axValue(opener.owner,"AXWindows") as? [AXUIElement],
              !original.contains(where:{ axText($0,"AXTitle") == title }),
              !before.contains(where:{$0.title == title || $0.layer != 0})
        else { throw UIProblem("file_window_busy") }
        // Do not reorder an existing independent conversation over the main window.
        if let focus = axValue(opener.owner,"AXFocusedWindow"), !CFEqual(focus,opener.main) {
            throw UIProblem("main_window_busy")
        }
        try check()
        if previous != app { activation = Date() }
        front = app
        try opener.activateMain(input)
        try check()
        let main = opener.surface
        let hit = CGPoint(x:25,y:main.frame.height.rounded()-23)
        try opener.checkMain(input)
        try main.select(app,count:1,point:hit,input:input,front:app)
        let (popup,point) = try readMenu(.files,anchor:CGPoint(x:main.frame.minX+hit.x,y:main.frame.minY+hit.y))
        try post(popup,point:point,context:false)
        let until = Date(timeIntervalSinceNow:1.75)
        repeat {
            wait(24)
            let windows = try surfaces()
            if windows.contains(popup) { continue }
            menu = nil
            let new = windows.filter { s in !before.contains(where:{ $0.id == s.id }) }
            if new.isEmpty { continue }
            guard new.count == 1, let result = new.first, result.layer == 0, result.title == title,
                  let chat = try ChatWindow.locate(app,title:title,files:true), chat.id == result.id,
                  !original.contains(where:{ CFEqual($0,chat.window) })
            else { throw UIProblem("window_changed") }
            window = chat
            owned = true
            releaseFocus()
            // The new window grows during its opening animation. Pin the ID and AX
            // object immediately, but wait for the final bounds in the background.
            wait(200)
            var last: ChatSurface?
            repeat {
                guard let stable = try surfaces().first(where:{ $0.id == chat.id && $0.title == title })
                else { throw UIProblem("window_changed") }
                pane = stable
                if stable == last {
                    try verify(stable)
                    return stable
                }
                last = stable
                wait(80)
            } while Date() < until
            throw UIProblem("window_changed")
        } while Date() < until
        throw UIProblem("file_window_unavailable")
    }

    private func search(_ pane: ChatSurface, _ target: DownloadTarget) throws {
        // This is a new, empty Chat Files search box. No select-all, paste, delete or Return.
        let hit = try layout(pane).emptySearch()
        try pane.select(app,count:1,point:hit,input:input,front:front)
        wait(85)
        let units = Array(target.name.utf16)
        let events: [CGEvent] = try [true,false].map { down in
            guard let event = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down)
            else { throw UIProblem("event_unavailable") }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength:units.count,unicodeString:units)
            return event
        }
        try verify(pane)
        for event in events { event.postToPid(app.processIdentifier) }
        wait(330)
    }

    private func match(_ surface: ChatSurface, _ target: DownloadTarget) throws -> DownloadLayout.Row {
        let until = Date(timeIntervalSinceNow:2.4)
        var problem = UIProblem("file_search_not_unique")
        repeat {
            let view = try layout(surface)
            do { return try view.selected(target) }
            catch let e as UIProblem { problem = e }
            wait(110)
        } while Date() < until
        throw problem
    }

    private func fetch(_ target: DownloadTarget, database: Bool, inspect: Bool) throws -> String {
        let surface = try open()
        try search(surface,target)
        let row = try match(surface,target)
        switch row.status {
        case .expired: throw UIProblem("file_expired")
        case .pending: return "download_pending"
        case .present: return "file_already_local"
        case .missing: break
        }
        // Verify the exact same candidate again once search has settled.
        let again = try layout(surface).selected(target)
        guard again.status == .missing, abs(again.point.y-row.point.y) <= 3,
              abs(again.point.x-row.point.x) <= 4 else { throw UIProblem("file_row_changed") }
        try post(surface,point:again.point,context:true)
        let anchor = CGPoint(x:surface.frame.minX+again.point.x,y:surface.frame.minY+again.point.y)
        let (popup,point) = try readMenu(.download,anchor:anchor)
        let fresh = try layout(popup,popup:true).command(.download)
        guard abs(fresh.y-point.y) <= 2, abs(fresh.x-point.x) <= 3 else { throw UIProblem("window_changed") }
        if inspect { return "download_ready" }
        try post(popup,point:fresh,context:false)
        let dismissed = Date(timeIntervalSinceNow:0.6)
        repeat {
            wait(24)
            if !(try surfaces()).contains(popup) { menu = nil; break }
        } while Date() < dismissed
        guard menu == nil else { throw UIProblem("download_unverified") }
        releaseFocus()
        if database {
            // WeChat can first advertise a download and only learn on request
            // that the remote copy has expired. Inspect the same row off-focus.
            for delay in [160, 340] {
                wait(delay)
                try check()
                if let status = try? layout(surface).selected(target).status {
                    if status == .expired { throw UIProblem("file_expired") }
                    if status != .missing { break }
                }
            }
            return "download_requested"
        }
        // Window-only clients cannot compare a file with the live message hash.
        // Observe the transition without borrowing the clipboard or searching other accounts.
        let until = Date(timeIntervalSinceNow:15)
        repeat {
            try check()
            if let status = try? layout(surface).selected(target).status {
                if status == .present { return "download_visible" }
                if status == .expired { throw UIProblem("file_expired") }
            }
            wait(500)
        } while Date() < until
        return "download_pending"
    }

    private func cleanup() -> String {
        defer {
            _ = try? check()
            releaseFocus()
        }
        if let popup = menu, (try? verify(popup,popup:true)) != nil {
            try? processKey(app,53) // Dismiss only this menu, never a window or search field.
            wait(65)
        }
        releaseFocus()
        guard owned, let chat = window, let surface = pane else { return "not_opened" }
        let settled = Date(timeIntervalSinceNow:0.72)
        while Date() < settled, hardwareInput() == input, (try? verify(surface)) == nil {
            wait(50)
        }
        guard hardwareInput() == input, (try? verify(surface)) != nil,
              let current = try? ChatWindow.locate(app,title:"聊天文件",files:true),
              current.id == chat.id, CFEqual(current.window,chat.window),
              let raw = axValue(chat.window,"AXCloseButton"), CFGetTypeID(raw) == AXUIElementGetTypeID(),
              let children = axValue(chat.window,"AXChildren") as? [AXUIElement],
              !children.contains(where:{ axText($0,"AXRole") == "AXSheet" })
        else { return "window_changed" }
        let button = raw as! AXUIElement
        guard children.contains(where:{ CFEqual($0,button) }), axText(button,"AXSubrole") == "AXCloseButton",
              axText(button,"AXRole") == "AXButton", axValue(button,"AXEnabled") as? Bool == true,
              (try? verify(surface)) != nil, AXUIElementPerformAction(button,"AXPress" as CFString) == .success
        else { return "close_unavailable" }
        let until = Date(timeIntervalSinceNow:0.85)
        repeat {
            wait(35)
            if let list = axValue(chat.owner,"AXWindows") as? [AXUIElement],
               !list.contains(where:{ CFEqual($0,chat.window) }),
               !wechatWindows().contains(where:{ $0.id == chat.id }) { return "closed" }
        } while Date() < until
        return "close_unconfirmed"
    }

    static func run(_ payload: Reply, database: Bool, inspect: Bool = false) throws -> Reply {
        let target = try DownloadTarget(payload,database:database)
        guard let app = wechatApp() else { throw UIProblem("wechat_not_running") }
        let driver: AttachmentDownload
        do {
            driver = try AttachmentDownload(app)
        } catch let e as UIProblem where e.code == "file_ocr_unavailable" && CommandLine.arguments.count == 2 {
            // Only the synthetic, pre-window check can reach this point. A fresh
            // Vision process gets one chance. Never replay a UI operation.
            return try MacMCP.native(payload,freshVision:true)
        }
        var result: Reply = ["saved":false,"verified":false,"retry":false]
        do { result["state"] = try driver.fetch(target,database:database,inspect:inspect) }
        catch let e as UIProblem { result["error"] = e.code }
        catch { result["error"] = "download_unverified" }
        if !database {
            result["file_name"] = target.name
            result["source"] = "wechat_file_manager"
        }
        result["window_cleanup"] = driver.cleanup()
        result["download_requested"] = driver.requested
        result["foreground_ms"] = driver.activeMS
        result["focus_restored"] = NSWorkspace.shared.frontmostApplication == driver.previous
        return result
    }
}

// Capture only the one permitted window in memory. An off-screen, replaced or
// non-shareable surface cannot qualify. Do not retain desktop frames or audio.
@available(macOS 14.0, *)
private final class FileScreenshot: @unchecked Sendable {
    private let done = DispatchSemaphore(value:0)
    private var image: CGImage?

    func capture(_ surface: ChatSurface, pid: pid_t) -> CGImage? {
        let until = Date(timeIntervalSinceNow:0.65)
        SCShareableContent.getExcludingDesktopWindows(true,onScreenWindowsOnly:true) { list,_ in
            guard Date() < until, let window = list?.windows.first(where: { $0.windowID == surface.id }),
                  window.owningApplication?.processID == pid, window.isOnScreen,
                  window.windowLayer == surface.layer, window.frame == surface.frame else {
                self.done.signal()
                return
            }
            let filter = SCContentFilter(desktopIndependentWindow:window)
            let config = SCStreamConfiguration()
            let scale = min(2, max(1, Double(filter.pointPixelScale)))
            config.width = Int(surface.frame.width*scale)
            config.height = Int(surface.frame.height*scale)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter:filter,configuration:config) { image,error in
                if error == nil { self.image = image }
                self.done.signal()
            }
        }
        repeat {
            if done.wait(timeout:.now()) == .success { return image }
            RunLoop.main.run(until:Date(timeIntervalSinceNow:0.004))
        } while Date() < until
        return nil
    }
}
