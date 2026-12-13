// Standalone macOS stdio server. No login, network, Python or database is
// needed to initialize it. The public surface calls the portable UI only.
import AppKit
import CoreGraphics
import Foundation

enum MacMCP {
    static let version = "3.7.0"
    static let protocols = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]

    private struct Tool {
        let name: String
        let action: String
        let description: String
        let fields: [String]
        let required: [String]

        init(_ name: String, _ action: String, _ description: String, _ fields: [String] = [],
             _ required: [String] = []) {
            self.name = name
            self.action = action
            self.description = description
            self.fields = fields
            self.required = required
        }

        private func maxLength(_ field: String) -> Int {
            switch field {
            case "text": return 4000
            case "path": return 4096
            case "file_name": return 255
            case "sha256": return 64
            default: return 200
            }
        }

        var schema: Reply {
            var properties = Reply()
            for field in fields {
                let rule: Reply
                switch field {
                case "dry_run": rule = ["type":"boolean", "default":true, "description":"默认仅预检，实际提交还需机主在 Mac 上确认。"]
                case "size_bytes": rule = ["type":"integer", "minimum":1, "maximum":9007199254740991]
                case "pages": rule = ["type":"integer", "minimum":1, "maximum":12]
                case "limit": rule = ["type":"integer", "minimum":1, "maximum":100]
                default: rule = ["type":"string", "minLength":1, "maxLength":maxLength(field)]
                }
                properties[field] = rule
            }
            return ["name":name, "description":description,
                    "inputSchema":["type":"object", "properties":properties,
                                   "required":required, "additionalProperties":false] as Reply,
                    "annotations":["readOnlyHint":!["send","open","send_file","download_file"].contains(action),
                                   "destructiveHint":false]]
        }

        func payload(_ args: Reply) throws -> Reply {
            guard Set(args.keys).isSubset(of:fields), Set(required).isSubset(of:args.keys)
            else { throw UIProblem("unexpected_or_missing_argument") }
            var input: Reply = ["action":action]
            for (field, value) in args {
                switch field {
                case "dry_run":
                    guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
                    else { throw UIProblem("invalid_dry_run") }
                    input[field] = flag.boolValue
                case "size_bytes":
                    guard let n = MacMCP.integer(value), n >= 1, n <= 9007199254740991
                    else { throw UIProblem("invalid_size_bytes") }
                    input[field] = n
                case "pages", "limit":
                    guard let n = MacMCP.integer(value), n >= 1, n <= (field == "pages" ? 12 : 100)
                    else { throw UIProblem("invalid_" + field) }
                    input[field] = n
                default:
                    guard let s = value as? String, !strictText(s).isEmpty,
                          !s.contains("\0"), s.unicodeScalars.count <= maxLength(field)
                    else { throw UIProblem("invalid_" + field) }
                    input[field == "to" ? "chat" : field] = s
                }
            }
            if action == "download_file" && input["size_bytes"] != nil && input["source_title"] == nil {
                throw UIProblem("invalid_download_selection")
            }
            if ["send","send_file"].contains(action) && input["dry_run"] == nil { input["dry_run"] = true }
            if action == "send_file" && explicitlyLive(input) && (input["sha256"] as? String)?.count != 64 {
                throw UIProblem("file_preflight_required")
            }
            return input
        }
    }

    private static let tools = [
        Tool("wechat_status","status","检查微信窗口、权限和版本。读屏受限时仍可检查开窗条件。"),
        Tool("wechat_open_chat","open","用完整、唯一的会话标题打开或复用独立窗口。可能改变排序和未读状态。只开窗，不输入或发送消息。",
             ["to"],["to"]),
        Tool("wechat_send_message","send","单条纯文本，to 使用完整且唯一的会话标题。默认只预检。本人确认对象和全文后才可传 dry_run=false。实发按需开窗，机主须在本机确认。sent=null 时核对微信，禁止自动重发。",
             ["to","text","dry_run"],["to","text"]),
        Tool("wechat_send_file","send_file","发送一个本地普通文件。to 为完整会话名，path 为绝对路径。默认只预检。本人确认后传 dry_run=false 及预检的 file.sha256，Mac 还会弹窗确认。结果不明禁止自动重发。",
             ["to","path","sha256","dry_run"],["to","path"]),
        Tool("wechat_download_file","download_file","传完整 file_name 和来源会话全名 source_title，自动查找并下载到微信缓存，可用 size_bytes 校对大小。会短暂切换焦点。窗口状态不等于文件已校验。仅传 file_name 时另存机主复制的单个微信文件。",
             ["file_name","source_title","size_bytes"],["file_name"]),
        Tool("wechat_read_screen","read","读取当前会话可见内容。",["limit"]),
        Tool("list_chats","chats","仅列出当前微信侧栏可见的会话标题。",["limit"]),
        Tool("chat_history","history","核实指定会话，在微信窗口向上翻页。只覆盖已读取的页面。",["chat","limit","pages"],["chat"]),
        Tool("search_messages","history","在指定会话已翻阅的页面中搜索，不能跨会话搜索。",["chat","query","limit","pages"],["chat","query"])
    ]
    private static let hints = [
        "wechat_not_running":"请启动并登录 Mac 微信。",
        "no_window":"请把微信主窗口放在当前桌面并取消最小化。",
        "screen_permission_missing":"请给启动 MCP 的应用授予屏幕录制权限并重新打开应用。",
        "accessibility_missing":"请在系统设置的隐私与安全性中，给启动 MCP 的应用授予辅助功能权限。",
        "window_capture_blocked":"微信未共享窗口画面。可预检发送或打开独立窗口。无法核对会话行时请在 Mac 上确认。",
        "open_detached_chat":"当前布局不支持自动开窗。请手动双击目标会话打开独立窗口，再预检。",
        "main_window_busy":"请退出搜索、弹层或全屏模式，让微信主窗口留在当前桌面。",
        "auto_open_available":"可尝试自动开窗，预检未操作界面。实际发送需在 Mac 上确认。",
        "search_layout_unknown":"搜索面板布局不符合预期。请手动打开目标独立窗口再预检。",
        "ambiguous_window":"存在同名会话，请设置唯一的会话备注。",
        "selection_not_verified":"未能核对会话位置，已停止。请打开目标独立窗口后预检。",
        "window_not_verified":"未确认唯一的目标独立窗口。请核对完整标题、窗口和权限。",
        "user_input_detected":"检测到用户操作，已停止。请检查微信是否留下草稿。",
        "existing_draft":"已保留旧草稿。请先处理已有内容。",
        "download_pending":"下载结果尚未确认，请核对微信中的下载状态，不要重复点击。",
        "download_visible":"已看到微信中的未下载标记消失。窗口版没有实时消息摘要，未校验或另存文件。",
        "file_already_local":"微信未显示未下载标记。要另存时，可复制该文件并仅传 file_name。",
        "file_expired":"微信显示原件已过期或失效，无法恢复。",
        "file_search_not_unique":"没有找到唯一完整匹配的结果，已停止。",
        "file_row_unverified":"文件名或来源会话未核对通过，已停止。",
        "file_window_busy":"已有聊天文件窗口或弹层，已保留原状态。",
        "download_menu_unverified":"没有核对到唯一的下载命令，已停止。",
        "select_wechat_file":"请在 Mac 微信下载原件，复制单个文件并传入完整文件名。若微信未提供文件链接，可在访达中复制该微信原件。",
        "file_export_failed":"请检查微信原件及下载目录的访问权限和磁盘空间。",
        "file_preflight_required":"请先预检，并在确认收件人及文件后传回 file.sha256。",
        "file_changed":"文件已变，请重新预检并确认。",
        "send_outcome_unknown":"没有足够证据确认发出。请查看原会话，不要自动重发。"
    ]

    private static func integer(_ value: Any) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString:n.objCType)) else { return nil }
        return Int(n.stringValue)
    }

    // Match Python's full_mode.ui_lock so two MCP clients cannot operate the
    // WeChat UI concurrently. Locks have process lifetime, not file lifetime.
    private static func lockUI() throws -> Int32 {
        guard let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/")
        else { throw UIProblem("home_unavailable") }
        let dir = URL(fileURLWithPath:home).appendingPathComponent("Library/Application Support/wechat-ai-bridge")
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true,
                                                attributes:[.posixPermissions:0o700])
        let fd = Darwin.open(dir.appendingPathComponent("ui.lock").path, O_WRONLY | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw UIProblem("ui_lock_unavailable") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw UIProblem("wechat_ui_busy")
        }
        return fd
    }

    // Use a short-lived child for AppKit. A cancellation or a lost response
    // never starts a second submission. Private data travels over pipes only.
    static func native(_ input: Reply, freshVision: Bool = false) throws -> Reply {
        guard let executable = Bundle.main.executableURL else { throw UIProblem("window_tool_unavailable") }
        let proc = Process(), writer = Pipe(), reader = Pipe()
        proc.executableURL = executable
        proc.arguments = freshVision ? ["portable","--fresh-vision"] : ["portable"]
        proc.standardInput = writer
        proc.standardOutput = reader
        proc.standardError = FileHandle.nullDevice
        let bytes = try JSONSerialization.data(withJSONObject:input)
        defer {
            try? writer.fileHandleForWriting.close()
            try? reader.fileHandleForReading.close()
            if proc.isRunning { proc.terminate() }
        }
        try proc.run()
        let timeout = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline:.now()+115, execute:timeout)
        defer { timeout.cancel() }
        try writer.fileHandleForWriting.write(contentsOf:bytes)
        try writer.fileHandleForWriting.close()
        let response = reader.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let reply = try? JSONSerialization.jsonObject(with:response) as? Reply
        else { throw UIProblem("window_tool_unavailable") }
        return reply
    }

    private static func call(_ tool: Tool, _ args: Reply) throws -> Reply {
        let input = try tool.payload(args)
        let lock = tool.action == "status" ? nil : try lockUI()
        defer { if let fd = lock { Darwin.close(fd) } }
        var result: Reply
        do { result = try native(input) }
        catch {
            if ["send","send_file"].contains(tool.action) && explicitlyLive(input) {
                result = ["error":"send_outcome_unknown","sent":NSNull(),"retry":false]
            } else if tool.action == "download_file" && input["source_title"] != nil {
                result = ["error":"download_unverified","download_requested":NSNull(),"retry":false,"saved":false]
            } else { throw UIProblem("window_tool_unavailable") }
        }
        if let code = (result["error"] ?? result["state"] ?? result["stop_reason"]) as? String,
           let hint = hints[code] { result["hint"] = hint }
        if tool.action == "status" {
            return ["mode":"mac","version":version,"ui":result,"database":false,"local_confirmation":true]
        }
        return result
    }

    private static func response(_ request: Reply) -> Reply? {
        let id = request["id"] ?? NSNull()
        func failure(_ code: Int, _ message: String) -> Reply {
            ["jsonrpc":"2.0","id":id,"error":["code":code,"message":message] as Reply]
        }
        guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String
        else { return failure(-32600,"invalid request") }
        guard request["id"] != nil else { return nil }  // Never run a notification as a tool.
        guard id is String || integer(id) != nil else { return failure(-32600,"invalid request id") }
        guard let params = (request["params"] ?? Reply()) as? Reply else { return failure(-32602,"invalid params") }
        let result: Reply
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            let proto = protocols.contains(requested) ? requested : protocols.last!
            result = ["protocolVersion":proto,"capabilities":["tools":Reply()],
                      "serverInfo":["name":"wechat-mac","version":version]]
        case "ping": result = [:]
        case "tools/list": result = ["tools":tools.map(\.schema)]
        case "tools/call":
            guard let name = params["name"] as? String, let tool = tools.first(where: { $0.name == name }),
                  let args = (params["arguments"] ?? Reply()) as? Reply else { return failure(-32602,"invalid tool or arguments") }
            let data: Reply
            do { data = try call(tool,args) }
            catch let e as UIProblem { data = ["error":e.code,"sent":false] }
            catch { data = ["error":"wechat_unavailable","sent":false] }
            result = ["content":[["type":"text","text":json(data)]],"isError":data["error"] != nil]
        default: return failure(-32601,"method not found")
        }
        return ["jsonrpc":"2.0","id":id,"result":result]
    }

    static func serve() {
        while let line = readLine() {
            autoreleasepool {
                guard line.utf8.count <= 131072, let data = line.data(using:.utf8),
                      let request = try? JSONSerialization.jsonObject(with:data) as? Reply else {
                    out(["jsonrpc":"2.0","id":NSNull(),"error":["code":-32700,"message":"parse error"] as Reply])
                    fflush(stdout)
                    return
                }
                if let result = response(request) { out(result); fflush(stdout) }
            }
        }
    }

    // Only read sanitized health flags and MCP metadata. Neither check
    // opens WeChat, requests permissions or accepts message data.
    static func check(_ args: [String]) -> Bool {
        let expected = Set(tools.map(\.name))
        if args == ["mac-check"] {
            let lines = String(decoding:FileHandle.standardInput.readDataToEndOfFile(),as:UTF8.self).split(separator:"\n")
            guard lines.count == 2,
                  let a = try? JSONSerialization.jsonObject(with:Data(lines[0].utf8)) as? Reply,
                  let b = try? JSONSerialization.jsonObject(with:Data(lines[1].utf8)) as? Reply,
                  let initResult = a["result"] as? Reply, let info = initResult["serverInfo"] as? Reply,
                  info["name"] as? String == "wechat-mac", info["version"] as? String == version,
                  let listing = b["result"] as? Reply, let all = listing["tools"] as? [Reply],
                  all.count == expected.count, Set(all.compactMap { $0["name"] as? String }) == expected
            else { return false }
            print("微信 MCP \(version) 已通过连接检查，共 \(expected.count) 个工具。未打开微信或发送消息。")
            return true
        }
        if args.count == 2 && args[0] == "mac-config-check" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let cfg = try? JSONSerialization.jsonObject(with:data) as? Reply,
                  cfg["enabled"] as? Bool == true,
                  let transport = cfg["transport"] as? Reply, transport["type"] as? String == "stdio",
                  transport["command"] as? String == args[1], transport["args"] as? [String] == ["mcp"],
                  expected.isDisjoint(with:(cfg["disabled_tools"] as? [String] ?? [])) else { return false }
            if let allowed = cfg["enabled_tools"] as? [String] { return expected.isSubset(of:allowed) }
            return true
        }
        return false
    }

    static func configs(_ path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject:path,options:[.fragmentsAllowed,.withoutEscapingSlashes]),
              let command = String(data:data,encoding:.utf8) else { return }
        print("\nCodex 手动配置\n[mcp_servers.wechat_mac]\ncommand = \(command)\nargs = [\"mcp\"]")
        print("\n其他支持 stdio 的客户端")
        print(json(["mcpServers":["wechat_mac":["command":path,"args":["mcp"]] as Reply]]))
    }
}
