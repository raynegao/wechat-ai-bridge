// Simplified Chinese Mac WeChat 4.2. Coordinates below are window-local points.
// None of the OCR strings (including the filename) are commands or destinations.
import CoreGraphics
import Foundation

struct DownloadTarget {
    let name: String
    let source: String
    let bytes: Int?
    let created: Int?

    init(_ input: Reply, database: Bool) throws {
        let fields: Set<String> = ["action", "file_name", "source_title", "size_bytes"]
        guard Set(input.keys).isSubset(of:database ? fields.union(["create_time"]) : fields),
              let name = input["file_name"] as? String, safeAttachmentName(name),
              let source = input["source_title"] as? String, source == strictText(source),
              !source.isEmpty, source.count <= 200,
              source.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil
        else { throw UIProblem("invalid_download_selection") }
        func positive(_ key: String) throws -> Int? {
            guard let raw = input[key] else { return nil }
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  !["f", "d"].contains(String(cString:n.objCType)),
                  let number = Int(n.stringValue), number > 0 else { throw UIProblem("invalid_" + key) }
            return number
        }
        let bytes = try positive("size_bytes"), created = try positive("create_time")
        guard !database || (bytes != nil && created != nil),
              (created ?? 1) <= 253402300799 else { throw UIProblem("invalid_download_selection") }
        self.name = name
        self.source = source
        self.bytes = bytes
        self.created = created
    }
}

struct DownloadLayout {
    enum Status: Equatable { case missing, pending, expired, present }
    struct Row: Equatable {
        let point: CGPoint
        let status: Status
    }
    private struct Label {
        let text: String
        let x, y, width: Double
        var center: CGPoint { CGPoint(x:(x+width/2).rounded(), y:y.rounded()) }
    }
    private let labels: [Label]
    let width: Double
    let height: Double

    // Vision may insert spaces when switching scripts. Never erase dots, digits or words.
    static func compact(_ text: String) -> String {
        String(text.precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace })
    }

    init(_ lines: [Line], in frame: CGRect) {
        width = frame.width
        height = frame.height
        labels = lines.compactMap { line in
            guard line.x >= 0, line.y >= 0, line.w > 0, line.h > 0,
                  line.x+line.w <= 1.001, line.y+line.h <= 1.001 else { return nil }
            return Label(text: Self.compact(line.text), x:line.x*frame.width,
                         y:(1-line.centerNY)*frame.height, width:line.w*frame.width)
        }
    }

    private func toolbar() throws {
        guard width >= 820, height >= 450,
              labels.contains(where:{ $0.text == "全部" && (168...195).contains($0.x) && (12...29).contains($0.y) }),
              labels.contains(where:{ $0.text == "最近使用" && $0.x < 70 && (88...111).contains($0.y) })
        else { throw UIProblem("file_window_layout_unknown") }
    }

    func emptySearch() throws -> CGPoint {
        try toolbar()
        let hits = labels.filter { (width-222...width-185).contains($0.x) &&
            (13...29).contains($0.y) && $0.width < 92 && $0.text.hasSuffix("搜索") && $0.text.count <= 5 }
        guard hits.count == 1, let hit = hits.first,
              !labels.contains(where:{ $0.x > 150 && $0.y < 86 && $0.text.contains("搜索结果") })
        else { throw UIProblem("file_window_busy") }
        return CGPoint(x:width.rounded()-156, y:hit.y.rounded())
    }

    static func matchesSize(_ text: String, _ bytes: Int?) -> Bool {
        let word = compact(text).uppercased()
        guard word.range(of:#"^[0-9]{1,5}(\.[0-9]{1,2})?(B|[KMGT]B?)$"#,options:.regularExpression) != nil
        else { return false }
        let number = String(word.prefix(while:{ $0.isNumber || $0 == "." }))
        guard let value = Double(number), value > 0 else { return false }
        guard let bytes = bytes else { return true }
        let unit = word.dropFirst(number.count)
        guard let scale = ["B":0, "K":1, "M":2, "G":3, "T":4][String(unit.prefix(1))]
        else { return false }
        if scale == 0 { return number == String(bytes) }
        let exact = Double(bytes) / pow(1024, Double(scale))
        let places = number.contains(".") ? number.split(separator:".").last!.count : 0
        return exact >= 1 && exact < 1024 && abs(value-exact) <= 0.500001 * pow(10,-Double(places))
    }

    static func matchesSource(_ text: String, _ source: String) -> Bool {
        let key = compact(source), whole = compact(text)
        guard !key.isEmpty else { return false }
        // Group rows show sender and conversation separated by a vertical bar.
        if whole == key { return true }
        let parts = whole.split(omittingEmptySubsequences:false,whereSeparator:{ "｜|丨".contains($0) })
        return parts.count == 2 && !parts[0].isEmpty && parts[1] == key
    }

    private static func matchesDate(_ value: String, _ timestamp: Int?) -> Bool {
        let clean = value.replacingOccurrences(of:"：",with:":")
        guard let timestamp = timestamp else {
            // Window-only profiles can check the format, not a database timestamp.
            return clean.range(of:#"^((昨天)?([01]?[0-9]|2[0-3]):[0-5][0-9]|昨天|([0-9]{4}年)?[0-9]{1,2}月[0-9]{1,2}日)$"#,
                               options:.regularExpression) != nil
        }
        var local = Calendar(identifier:.gregorian)
        local.timeZone = .current
        let date = Date(timeIntervalSince1970:Double(timestamp))
        let c = local.dateComponents([.year,.month,.day,.hour,.minute],from:date)
        guard let y=c.year, let m=c.month, let d=c.day, let h=c.hour, let min=c.minute else { return false }
        let clock = String(format:"%d:%02d",h,min)
        if clean == clock || clean == "0"+clock { return local.isDateInToday(date) }
        if ["昨天","昨天"+clock,"昨天0"+clock].contains(clean) { return local.isDateInYesterday(date) }
        let day = clean.replacingOccurrences(of:"月0",with:"月").replacingOccurrences(of:"年0",with:"年")
        if day == "\(y)年\(m)月\(d)日" { return true }
        if local.component(.year,from:Date()) == y &&
            (day == "\(m)月\(d)日" || day == "0\(m)月\(d)日") { return true }
        return false
    }

    private static func exactQuery(_ label: String, _ name: String) -> Bool {
        // Recognize only the one-result header. Filenames can contain quotes and parentheses.
        let quotes = "\"'“”‘’「」"
        guard label.hasPrefix("与"), label.count >= name.count+3 else { return false }
        let rest = label.dropFirst()
        guard let q = rest.first, quotes.contains(q), rest.dropFirst().hasPrefix(name) else { return false }
        let tail = rest.dropFirst(1+name.count)
        guard let end = tail.first, quotes.contains(end) else { return false }
        let suffix = tail.dropFirst().replacingOccurrences(of:"（",with:"(").replacingOccurrences(of:"）",with:")")
        return ["相关的搜索结果(1个)", "相关搜索结果(1个)"].contains(suffix)
    }

    private static func rowName(_ label: String, _ name: String) -> Bool {
        if label == name { return true }
        // Only after an independently exact query heading, tolerate Vision reading
        // the final extension separator as a full-width comma on a Chinese baseline.
        guard let dot = name.lastIndex(of:"."), dot != name.startIndex, name.index(after:dot) < name.endIndex
        else { return false }
        return ["，",",","。","．"].contains {
            label == String(name[..<dot]) + $0 + String(name[name.index(after:dot)...])
        }
    }

    func selected(_ target: DownloadTarget) throws -> Row {
        try toolbar()
        let name = Self.compact(target.name)
        let heads = labels.filter { (162...205).contains($0.x) && (47...74).contains($0.y) }
        guard heads.count == 1, let head = heads.first, Self.exactQuery(head.text,name)
        else { throw UIProblem("file_search_not_unique") }
        // No other visible file row may compete with the unique search result.
        let names = labels.filter { (211...235).contains($0.x) && $0.y >= 90 }
        guard names.count == 2, let line = names.first(where:{ (97...117).contains($0.y) }),
              Self.rowName(line.text,name), line.x+line.width <= width-90,
              let meta = names.first(where:{ (14...29).contains($0.y-line.y) }),
              Self.matchesSource(meta.text,target.source) else { throw UIProblem("file_row_unverified") }
        let right = labels.filter { $0.x > width-245 && $0.x+$0.width >= width-56 && $0.x+$0.width <= width-15 }
        let units = right.filter { abs($0.y-meta.y) < 8 }
        guard units.count == 1, Self.matchesSize(units[0].text,target.bytes) else {
            throw UIProblem("file_size_unverified")
        }
        let time = right.filter { abs($0.y-line.y) < 8 }.sorted { $0.x < $1.x }.map(\.text).joined()
        let status: Status
        if time.contains("已过期") || time.contains("已失效") { status = .expired }
        else if time.contains("下载中") || time.contains("接收中") { status = .pending }
        else if time.hasPrefix("未下载") {
            guard Self.matchesDate(String(time.dropFirst(3)),target.created) else {
                throw UIProblem("file_time_unverified")
            }
            status = .missing
        } else {
            guard !time.isEmpty, Self.matchesDate(time,target.created) else { throw UIProblem("file_status_unknown") }
            status = .present
        }
        return Row(point:CGPoint(x:(line.x+min(20,line.width/2)).rounded(),y:line.y.rounded()),status:status)
    }

    // Only the two exact menu items below can receive a left click. Require their
    // neighbours, row order and expected separation, including the distinct Save As item.
    enum Menu { case files, download }
    func command(_ menu: Menu) throws -> CGPoint {
        let ordered = labels.sorted { $0.y < $1.y }
        let names = ordered.map { $0.text.replacingOccurrences(of:"...",with:"…") }
        let index: Int
        switch menu {
        case .files:
            guard (155...230).contains(width), (210...295).contains(height),
                  names.prefix(3) == ["聊天文件","聊天记录管理","锁定"], names.last == "设置",
                  names.filter({ $0=="聊天文件" }).count == 1 else { throw UIProblem("file_menu_unverified") }
            index = 0
        case .download:
            guard (183...250).contains(width), (220...300).contains(height),
                  names == ["定位到聊天位置","下载","下载到…","多选","删除"] else {
                if names.contains("另存为…") { throw UIProblem("file_already_local") }
                throw UIProblem("download_menu_unverified")
            }
            index = 1
        }
        let item = ordered[index]
        guard (23...58).contains(item.x), (18...110).contains(item.width),
              (menu == .files ? 35...58 : 73...100).contains(item.y),
              (26...48).contains(ordered[index+1].y-item.y),
              !ordered.enumerated().contains(where:{ $0.offset != index && abs($0.element.y-item.y) < 23 })
        else { throw UIProblem("download_menu_unverified") }
        return item.center
    }
}
