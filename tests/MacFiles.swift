import AppKit
import Foundation
func attachmentChecks() throws {
    try downloadChecks()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        .resolvingSymlinksInPath()
    let fm = FileManager.default
    let folder = dir.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/wxid_fixture/msg/file/2026-03")
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? fm.removeItem(at:dir) }
    let file = folder.appendingPathComponent("资料 #1 100%.txt")
    let bytes = Data("abc".utf8)
    try bytes.write(to:file)
    let request: Reply = ["action":"send_file","path":file.path,"chat":"example","dry_run":true]
    let upload = try VerifiedUpload(request)
    precondition(upload.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    try upload.put(on:board)
    precondition(upload.matches(board))
    let source = try SelectedAttachment.source(file,name:file.lastPathComponent,home:dir)
    let exported = try SelectedAttachment.save(source,home:dir)
    let output = URL(fileURLWithPath:exported["path"] as! String)
    let saved = try Data(contentsOf:output)
    precondition(exported["sha256"] as? String == upload.sha256 && saved == bytes)
    let again = try SelectedAttachment.save(source,home:dir)
    precondition(again["reused"] as? Bool == true)
    try Data("def".utf8).write(to:output)
    let conflict = try SelectedAttachment.save(source,home:dir)
    precondition(conflict["path"] as? String != output.path)
    let other = folder.appendingPathComponent("other.txt")
    try bytes.write(to:other)
    board.clearContents()
    board.writeObjects([file as NSURL,other as NSURL])
    precondition(!upload.matches(board))
    board.clearContents()
    board.setString(file.path,forType:.string)
    precondition(!upload.matches(board))
    let link = folder.appendingPathComponent("link.txt")
    try fm.createSymbolicLink(at:link,withDestinationURL:file)
    precondition((try? SelectedAttachment.source(link,name:"link.txt",home:dir)) == nil)
    precondition((try? SelectedAttachment.source(other,name:file.lastPathComponent,home:dir)) == nil)
    precondition((try? SelectedAttachment.source(output,name:output.lastPathComponent,home:dir)) == nil)
    precondition((try? VerifiedUpload(request.merging(["path":link.path]) { _,new in new })) == nil)
    precondition((try? VerifiedUpload(request.merging(["dry_run":false]) { _,new in new })) == nil)
    precondition((try? VerifiedUpload(request.merging(["text":"extra"]) { _,new in new })) == nil)
    precondition(!safeAttachmentName("../test") && !safeAttachmentName(".hidden") && !safeAttachmentName("file\u{202e}txt"))
    let originalPath = file.path
    var stagedPath = ""
    do {
        let requestLive = request.merging(["dry_run":false,"sha256":upload.sha256]) { _,new in new }
        let staged = try VerifiedUpload(requestLive)
        stagedPath = staged.url.path
        precondition(stagedPath != originalPath && staged.url.lastPathComponent == file.lastPathComponent)
        precondition(staged.confirmation.contains(originalPath) && !staged.confirmation.contains(stagedPath))
        let stagedBytes = try Data(contentsOf:staged.url)
        precondition(stagedBytes == bytes)
        board.clearContents()
        board.setString("原剪贴板",forType:.string)
        let clipboard = try FileClipboard(board)
        try clipboard.put(staged)
        let attr = "fixture"
        guard setxattr(stagedPath,"com.example.wechat-file-test",attr,attr.utf8.count,0,0) == 0
        else { throw UIProblem("metadata_fixture_failed") }
        try staged.revalidate()
        precondition(staged.matches(board))
        precondition(getxattr(originalPath,"com.example.wechat-file-test",nil,0,0,0) < 0)
        let wechat = NSPasteboardItem()
        wechat.setString(staged.url.absoluteString.replacingOccurrences(of:"file:///",with:"file://localhost/"),forType:.fileURL)
        board.clearContents()
        board.writeObjects([wechat])
        try clipboard.verifyCopy(of:staged)
        clipboard.restore()
        precondition(board.string(forType:.string) == "原剪贴板")
        let takeover = try FileClipboard(board)
        try takeover.put(staged)
        board.clearContents()
        board.setString("新内容",forType:.string)
        precondition((try? takeover.verifyCopy(of:staged)) == nil)
        takeover.restore()
        precondition(board.string(forType:.string) == "新内容")
        let changed = try FileClipboard(board)
        try changed.put(staged)
        try staged.put(on:board)
        try Data("def".utf8).write(to:staged.url)
        precondition((try? changed.verifyCopy(of:staged)) == nil)
        changed.restore()
        precondition(board.string(forType:.string) == "新内容")
    }
    precondition(!fm.fileExists(atPath:stagedPath))
    try Data("xyz".utf8).write(to:file)
    precondition((try? upload.revalidate()) == nil)
    let live = request.merging(["dry_run":false,"sha256":upload.sha256]) { _,new in new }
    precondition((try? VerifiedUpload(live)) == nil)
    print("离线文件校验、独立剪贴板和防覆盖测试通过。")
}

// Synthetic window geometry only. No real Vision, clipboard, AX or WeChat calls.
func downloadChecks() throws {
    func line(_ value:String,_ x:Double,_ y:Double,_ width:Double,_ frame:CGRect) -> Line {
        let w = Double(frame.width), h = Double(frame.height)
        return Line(text:value, x:x/w, y:1.0-(y+7.0)/h, w:width/w, h:14.0/h)
    }
    func reject<T>(_ operation:() throws -> T) {
        do { _ = try operation(); preconditionFailure("unsafe file selection") }
        catch is UIProblem {}
        catch { preconditionFailure("unexpected file error") }
    }
    let file = "会议纪要.pdf"
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = .current
    let timestamp = Int(calendar.date(from:DateComponents(year:2025,month:12,day:19,hour:15))!.timeIntervalSince1970)
    let input: Reply = ["action":"fetch_file","file_name":file,"source_title":"读书会",
                        "size_bytes":1550000,"create_time":timestamp]
    let target = try DownloadTarget(input,database:true)
    reject { try DownloadTarget(input,database:false) }
    for (field, bad) in [("file_name","../file.pdf" as Any),("source_title","a\nb"),
                         ("size_bytes",true),("size_bytes",1.3),("create_time",0),("path","/tmp")] {
        var changed = input
        changed[field] = bad
        reject { try DownloadTarget(changed,database:true) }
    }
    let frame = CGRect(x:100,y:180,width:900,height:560)
    func field(_ value:String,_ x:Double,_ y:Double,_ width:Double=68) -> Line { line(value,x,y,width,frame) }
    let top = [field("全部",179,21),field("最近使用",43,99)]
    let blank = DownloadLayout(top+[field("Q. 搜索",692,21,43)],in:frame)
    let search = try blank.emptySearch()
    precondition(search == CGPoint(x:744,y:21))
    let heading = field("与“会议纪要.pdf”相关的搜索结果（1个）",176,61,300)
    let expected = top+[heading,field("会议纪要，pdf",223,109,170),field("示例｜读书会",223,129,130),
                        field("未下载 2025年12月19日",726,108,141),field("1.5M",831,128,36)]
    let ui = DownloadLayout(expected,in:frame)
    let hit = try ui.selected(target)
    precondition(hit.status == .missing && hit.point == CGPoint(x:243,y:109))
    reject { try ui.emptySearch() }
    reject { try DownloadLayout(expected+[field(file,223,181)],in:frame).selected(target) }
    for (i,replacement) in [(0,field("其他",179,21)),(1,field("最近使用",405,99)),
            (2,field("与“会议纪要.pdf”相关的搜索结果（2个）",176,61)),
            (2,field("与“会议纪要，pdf”相关的搜索结果（1个）",176,61)),
            (3,field("会议纪要2.pdf",223,109)),(4,field("示例｜大读书会",223,129)),
            (4,field("示例｜读书会2",223,129)),(5,field("未下载 2025年12月18日",726,108,141)),
            (6,field("1.5G",831,128,36)),(6,field("1.5M",831,180,36))] {
        var changed = expected
        changed[i] = replacement
        reject { try DownloadLayout(changed,in:frame).selected(target) }
    }
    for (text,state) in [("已过期",DownloadLayout.Status.expired),("接收中",.pending),
                         ("下载中",.pending),("2025年12月19日",.present)] {
        var changed = expected
        changed[5] = field(text,726,108,141)
        let found = try DownloadLayout(changed,in:frame).selected(target)
        precondition(found.status == state)
    }
    precondition(DownloadLayout.matchesSource("姓名 | 读书会","读书会"))
    precondition(!DownloadLayout.matchesSource("第二读书会","读书会"))
    precondition(DownloadLayout.matchesSize("29 B",29))
    precondition(!DownloadLayout.matchesSize("29 B",30))
    precondition(DownloadLayout.matchesSize("3.2 KB",3277))
    let box = CGRect(x:0,y:0,width:210,height:252)
    func command(_ labels:[String], _ shift:Double=0) throws -> CGPoint {
        let y = [45.0,88+shift,122,163,207]
        let lines = zip(labels,y).map { line($0,35,$1,30,box) }
        return try DownloadLayout(lines,in:box).command(.download)
    }
    let standard = ["定位到聊天位置","下载","下载到…","多选","删除"]
    let action = try command(standard)
    precondition(action == CGPoint(x:50,y:88))
    for label in ["下载到…","下载并打开","下载文件","复制","删除","打开","转发…","另存为…","取消下载"] {
        var changed = standard
        changed[1] = label
        reject { try command(changed) }
    }
    reject { try command(Array(standard.dropLast())) }
    reject { try command(standard,32) }
    let menu = CGRect(x:0,y:0,width:176,height:238)
    let items = zip(["聊天文件","聊天记录管理","锁定","意见反馈","设置"],[47.0,83,119,155,191])
        .map { line($0,39,$1,58,menu) }
    let open = try DownloadLayout(items,in:menu).command(.files)
    precondition(open == CGPoint(x:68,y:47))
    reject { try DownloadLayout(Array(items.dropFirst()),in:menu).command(.files) }
    reject { try DownloadLayout(items,in:menu).command(.download) }
}
