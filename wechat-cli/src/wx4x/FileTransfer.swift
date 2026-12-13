// Local attachments only. Never fetch network paths, inspect databases or launch a document.
import AppKit
import CryptoKit
import Foundation

private let uploadLimit = 1024 * 1024 * 1024
private let fileBlock = 1024 * 1024

func safeAttachmentName(_ s: String) -> Bool {
    let bad = CharacterSet.controlCharacters.union(.newlines)
        .union(CharacterSet(charactersIn:"/\\:\u{061c}\u{200e}\u{200f}\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}"))
    return !s.isEmpty && !s.hasPrefix(".") && strictText(s) == s && s.utf8.count <= 255 &&
        s.rangeOfCharacter(from:bad) == nil
}

private struct FileStamp: Equatable {
    let dev: dev_t
    let ino: ino_t
    let size: off_t
    let modified, changed: [Int]

    init(_ raw: stat) throws {
        guard raw.st_mode & S_IFMT == S_IFREG else { throw UIProblem("not_regular_file") }
        guard raw.st_size > 0 else { throw UIProblem("invalid_file_size") }
        dev = raw.st_dev
        ino = raw.st_ino
        size = raw.st_size
        modified = [raw.st_mtimespec.tv_sec, raw.st_mtimespec.tv_nsec]
        changed = [raw.st_ctimespec.tv_sec, raw.st_ctimespec.tv_nsec]
    }

    func sameFile(_ other: FileStamp) -> Bool {
        dev == other.dev && ino == other.ino && size == other.size && modified == other.modified
    }

    static func at(_ url: URL) throws -> FileStamp {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw UIProblem("file_unavailable") }
        return try FileStamp(info)
    }

    static func from(_ file: FileHandle) throws -> FileStamp {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw UIProblem("file_unavailable") }
        return try FileStamp(info)
    }
}

private func readLocalFile(_ url: URL, stamp: FileStamp, copyTo destination: FileHandle? = nil) throws -> String {
    let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { throw UIProblem("file_unavailable") }
    let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    defer { try? file.close() }
    guard try FileStamp.from(file) == stamp else { throw UIProblem("file_changed") }
    var digest = SHA256()
    var remaining = Int(stamp.size)
    while remaining > 0 {
        guard let data = try file.read(upToCount:min(remaining,fileBlock)), !data.isEmpty
        else { throw UIProblem("file_changed") }
        remaining -= data.count
        digest.update(data:data)
        try destination?.write(contentsOf:data)
    }
    guard try FileStamp.from(file) == stamp, try FileStamp.at(url) == stamp else { throw UIProblem("file_changed") }
    if let output = destination {
        // Preserve the original Gatekeeper tag only. Do not copy execute permissions or Finder metadata.
        var tag = [UInt8](repeating:0,count:65536)
        let count = fgetxattr(fd, "com.apple.quarantine", &tag, tag.count, 0, 0)
        if count > 0 {
            guard fsetxattr(output.fileDescriptor, "com.apple.quarantine", &tag, count, 0, 0) == 0
            else { throw UIProblem("file_export_failed") }
        } else if count < 0 && errno != ENOATTR && errno != ENOTSUP {
            throw UIProblem("file_export_failed")
        }
    }
    return digest.finalize().map { String(format:"%02x",$0) }.joined()
}

// Keep WeChat's quarantine metadata changes away from the owner's document.
// A live transfer uses an isolated, same-name copy. Keep a pending draft's
// backing file in the user's temporary directory if no receipt is available.
final class TransferCopy {
    let url: URL
    var pending = false

    init(name: String) throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("wechat-transfer-" + UUID().uuidString,isDirectory:true)
        guard Darwin.mkdir(directory.path,0o700) == 0 else { throw UIProblem("file_staging_failed") }
        url = directory.appendingPathComponent(name,isDirectory:false)
    }

    func writer() throws -> FileHandle {
        let fd = Darwin.open(url.path,O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw UIProblem("file_staging_failed") }
        return FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }

    func remove() {
        // Never recurse into an unexpected directory, even if the temporary name was replaced.
        _ = Darwin.unlink(url.path)
        _ = Darwin.rmdir(url.deletingLastPathComponent().path)
    }

    deinit { if !pending { remove() } }
}

final class VerifiedUpload {
    let url: URL
    let sha256: String
    let staging: TransferCopy?
    private let original: URL
    private let sourceStamp: FileStamp
    private var stamp: FileStamp

    init(_ request: Reply) throws {
        guard request["action"] as? String == "send_file",
              Set(request.keys).isSubset(of:["action","chat","path","sha256","target_token","dry_run"]),
              let path = request["path"] as? String, path.hasPrefix("/"), !path.hasPrefix("//"),
              path.utf8.count <= 4096, !path.contains("\0"), !path.hasSuffix("/"),
              !path.split(separator:"/").contains("..") else { throw UIProblem("absolute_file_required") }
        let url = URL(fileURLWithPath:path,isDirectory:false)
        guard safeAttachmentName(url.lastPathComponent) else { throw UIProblem("unsafe_file_name") }
        let before = try FileStamp.at(url)
        guard before.size <= uploadLimit else { throw UIProblem("invalid_file_size") }
        let expected = request["sha256"] as? String
        if explicitlyLive(request) && expected == nil { throw UIProblem("file_preflight_required") }
        let staging = explicitlyLive(request) ? try TransferCopy(name:url.lastPathComponent) : nil
        let digest: String
        do {
            let output = try staging?.writer()
            defer { try? output?.close() }
            digest = try readLocalFile(url,stamp:before,copyTo:output)
            try output?.synchronize()
        } catch let e as UIProblem { throw e }
        catch { throw UIProblem("file_staging_failed") }
        if request["sha256"] != nil && expected != digest { throw UIProblem("file_changed") }
        self.original = url
        self.sourceStamp = before
        self.staging = staging
        self.url = staging?.url ?? url
        self.sha256 = digest
        stamp = try FileStamp.at(self.url)
        guard stamp.size == before.size else { throw UIProblem("file_changed") }
    }

    var summary: Reply { ["file_name":original.lastPathComponent,"size_bytes":sourceStamp.size,"sha256":sha256] }
    var confirmation: String { "文件位置\n\(original.path)\n\n大小 \(sourceStamp.size) 字节\nSHA-256\n\(sha256)" }

    func revalidate() throws {
        if staging != nil {
            guard try FileStamp.at(original) == sourceStamp else { throw UIProblem("file_changed") }
        }
        let observed = try FileStamp.at(url)
        // Pasting can add a quarantine attribute. Only accept that metadata
        // change after rehashing the same inode, size and modification time.
        if observed != stamp {
            guard stamp.sameFile(observed), try readLocalFile(url,stamp:observed) == sha256
            else { throw UIProblem("file_changed") }
            stamp = observed
        }
    }

    // One file URL, with no text/image payload. Standard Finder-style file transfer.
    func put(on board: NSPasteboard) throws {
        try revalidate()
        board.clearContents()
        guard board.writeObjects([url as NSURL]), matches(board) else { throw UIProblem("clipboard_unavailable") }
    }

    func matches(_ board: NSPasteboard) -> Bool {
        guard let items = board.pasteboardItems, items.count == 1, let item = items.first,
              !item.types.contains(.png), !item.types.contains(.tiff),
              let copied = exactClipboardFile(item), copied.path == url.path,
              (try? revalidate()) != nil else { return false }
        if let text = item.string(forType:.string), !text.isEmpty,
           ![url.path, url.absoluteString, url.lastPathComponent].contains(text) { return false }
        return true
    }
}

func exactClipboardFile(_ item: NSPasteboardItem) -> URL? {
    guard let value = item.string(forType:.fileURL), let url = URL(string:value),
          url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost",
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.path.hasPrefix("/"), !url.path.hasPrefix("//"), !url.path.contains("\0"),
          !url.path.split(separator:"/").contains("..") else { return nil }
    return url
}

// A copy from the WeChat editor advances changeCount. Recognize our own URL
// before rehashing so even a failed verification restores the previous clipboard.
// Never replace a new clipboard supplied by the user or another application.
final class FileClipboard {
    let board: NSPasteboard
    private let saved: Clip
    private var version: Int?
    var owns: Bool { version == board.changeCount }

    init(_ board: NSPasteboard = .general) throws {
        self.board = board
        saved = Clip(board)
        let before = board.changeCount
        try saved.save()
        guard before == board.changeCount else { throw UIProblem("clipboard_changed") }
        version = before
    }

    private func containsOnly(_ url: URL) -> Bool {
        guard let items = board.pasteboardItems, items.count == 1 else { return false }
        return exactClipboardFile(items[0])?.path == url.path
    }

    func put(_ file: VerifiedUpload) throws {
        guard owns, let before = version else { throw UIProblem("clipboard_changed") }
        version = nil
        do {
            try file.put(on:board)
            version = board.changeCount
        } catch {
            if (board.changeCount == before + 1 && (board.pasteboardItems ?? []).isEmpty) || containsOnly(file.url) {
                version = board.changeCount
            }
            throw error
        }
    }

    func verifyCopy(of file: VerifiedUpload) throws {
        let copy = board.changeCount
        guard version != nil, copy != version, containsOnly(file.url), board.changeCount == copy
        else { throw UIProblem("file_draft_not_verified") }
        version = copy
        guard file.matches(board), owns else { throw UIProblem("file_draft_not_verified") }
    }

    func restore() {
        if owns { saved.restore() }
        version = nil
    }
}

// Keep the caller in control of the clipboard. Any result after a paste that cannot
// be verified is uncertain, including when a client opens a confirmation dialog.
func pasteVerifiedFile(_ file: VerifiedUpload, target: ChatWindow, input: [UInt32],
                       actions: [String:AXUIElement], cleanup: PendingClose?) throws -> Reply {
    let clip = try FileClipboard()
    try target.verify(input)
    defer { clip.restore() }
    try clip.put(file)
    try file.revalidate()
    guard file.matches(clip.board), clip.owns else { throw UIProblem("clipboard_changed") }
    try target.key(9,input,.maskCommand)
    file.staging?.pending = true
    cleanup?.attachment = file.staging
    do {
        wait(320)
        try target.key(0,input,.maskCommand)
        wait(125)
        guard try enabled(actions,"C"), try enabled(actions,"X") else { throw UIProblem("file_draft_not_verified") }
        guard clip.owns else { throw UIProblem("clipboard_changed") }
        try target.key(8,input,.maskCommand)
        for _ in 0..<18 {
            wait(30)
            if !clip.owns { break }
        }
        try target.verify(input)
        try clip.verifyCopy(of:file)
        try target.key(124,input)
        wait(70)
        try file.revalidate()
        guard clip.owns, file.matches(clip.board), clip.owns else { throw UIProblem("clipboard_changed") }
        try target.key(36,input)
        wait(260)
        cleanup?.prepare(target,input,actions)
        return ["result":"submitted","state":"send_outcome_unknown","sent":NSNull(),"submitted":true,
                "retry":false,"route":"window_keyboard","draft_verified":true,"file_verified":true]
    } catch {
        return ["error":"send_outcome_unknown","state":"send_outcome_unknown","sent":NSNull(),
                "detail":(error as? UIProblem)?.code ?? "file_draft_not_verified",
                "retry":false,"submit_key":false,"route":"window_keyboard"]
    }
}

// Without a database, the owner selects the message in WeChat and copies a single file.
// Never enumerate accounts or accept an arbitrary source path from a model.
enum SelectedAttachment {
    static func source(_ url: URL, name: String, home: URL) throws -> URL {
        let root = home.appendingPathComponent("Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files")
        let path = url.pathComponents
        let prefix = root.pathComponents
        guard path.count == prefix.count + 5, path.starts(with:prefix), path[prefix.count].hasPrefix("wxid_"),
              path.suffix(4).prefix(2).elementsEqual(["msg","file"]),
              path[path.count-2].range(of:"^[0-9]{4}-(0[1-9]|1[0-2])$",options:.regularExpression) != nil,
              safeAttachmentName(name), url.lastPathComponent == name,
              url.resolvingSymlinksInPath().path == url.path else { throw UIProblem("select_wechat_file") }
        return url
    }

    static func save(_ source: URL, home: URL) throws -> Reply {
        let stamp = try FileStamp.at(source)
        let dir = home.appendingPathComponent("Downloads/WeChat Files",isDirectory:true)
        let manager = FileManager.default
        try manager.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard dir.resolvingSymlinksInPath().path == dir.path else { throw UIProblem("file_export_failed") }
        let temporary = dir.appendingPathComponent(".wechat-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw UIProblem("file_export_failed") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close(); try? manager.removeItem(at:temporary) }
        let hash = try readLocalFile(source,stamp:stamp,copyTo:handle)
        try handle.synchronize()
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
        for n in 0..<1000 {
            let leaf = n == 0 ? source.lastPathComponent : "\(stem) (\(n))\(ext)"
            let path = dir.appendingPathComponent(leaf)
            let linked = Darwin.link(temporary.path,path.path) == 0
            if !linked {
                guard errno == EEXIST else { throw UIProblem("file_export_failed") }
                guard let existing = try? FileStamp.at(path), existing.size == stamp.size,
                      (try? readLocalFile(path,stamp:existing)) == hash else { continue }
            }
            return ["saved":true,"source":"wechat_selection","path":path.path,"file_name":source.lastPathComponent,
                    "size_bytes":stamp.size,"sha256":hash,"reused":!linked]
        }
        throw UIProblem("too_many_name_conflicts")
    }

    static func download(_ request: Reply) throws -> Reply {
        guard Set(request.keys) == Set(["action","file_name"]),
              let filename = request["file_name"] as? String, safeAttachmentName(filename),
              let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/")
        else { throw UIProblem("invalid_file_name") }
        let board = NSPasteboard.general
        let version = board.changeCount
        guard let items = board.pasteboardItems, items.count == 1,
              let file = exactClipboardFile(items[0]), board.changeCount == version
        else { throw UIProblem("select_wechat_file") }
        let root = URL(fileURLWithPath:home,isDirectory:true).resolvingSymlinksInPath()
        let selected = try source(file,name:filename,home:root)
        do { return try save(selected,home:root) }
        catch { throw UIProblem("file_export_failed") }
    }
}
