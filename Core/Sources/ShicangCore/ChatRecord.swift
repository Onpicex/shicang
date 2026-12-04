import Foundation

// MARK: 微信聊天记录：多选消息 → 复制 → 粘贴发给机器人，收到的几条消息拼回一段对话

/// 微信「多选 → 复制」给出的文字是固定格式，每条消息三部分、消息之间空一行：
///
///     发言人
///     2026年12月04日  8:23
///     内容（可以多行）
///
/// 图片、文件在文字里只有一行占位（`[图片] 文件名`、`[文件] 文件名`），实物是随后单独的一条图片/文件消息；
/// 链接卡片是 `[链接] 标题 网址`。电脑版把几条消息的文字合成一条发，手机版一条消息发一条，格式相同。
public enum ChatRecord {
    public static let extractor = "wechat-chat@1"

    /// 机器人收到的一条消息（附件已经取回来了；取不到的 data 为 nil）
    public struct Incoming: Sendable {
        public enum Body: Sendable {
            case text(String)
            case image(Data?)
            case file(name: String, data: Data?)
            case other                   // 视频、语音等：不存
        }
        public var id: String
        public var body: Body
        public init(id: String, body: Body) { self.id = id; self.body = body }
    }

    enum Part: Equatable {
        case text(String)
        case image(name: String)
        case file(name: String)
        case link(title: String, url: String)
    }

    struct Entry: Equatable {
        var speaker: String?
        var time: Date?
        var parts: [Part]
    }

    // MARK: 解析文字

    static func parseDateLine(_ line: String) -> Date? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let m = try? #/^(\d{4})年(\d{1,2})月(\d{1,2})日\s+(\d{1,2}):(\d{2})$/#.wholeMatch(in: t) else { return nil }
        var c = DateComponents()
        c.year = Int(m.1); c.month = Int(m.2); c.day = Int(m.3); c.hour = Int(m.4); c.minute = Int(m.5)
        guard let mo = c.month, (1...12).contains(mo), let d = c.day, (1...31).contains(d),
              let h = c.hour, h < 24, let mi = c.minute, mi < 60 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: c)
    }

    /// 一段文字 → 若干条消息。不是聊天记录格式（用户自己打的字、单独一个链接）时返回 nil
    static func parse(_ text: String) -> [Entry]? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        func blank(_ i: Int) -> Bool { lines[i].trimmingCharacters(in: .whitespaces).isEmpty }
        // 每条消息的开头：发言人一行（前面是空行或文字开头）＋紧跟的日期一行
        var starts: [(name: Int, date: Date)] = []
        for i in lines.indices.dropFirst() {
            guard let d = parseDateLine(lines[i]), !blank(i - 1), parseDateLine(lines[i - 1]) == nil,
                  i == 1 || blank(i - 2) else { continue }
            starts.append((i - 1, d))
        }
        guard let first = starts.first, lines[..<first.name].allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        var out: [Entry] = []
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].name : lines.count
            var body = Array(lines[(s.name + 2)..<end])
            while let l = body.last, l.trimmingCharacters(in: .whitespaces).isEmpty { body.removeLast() }
            while let l = body.first, l.trimmingCharacters(in: .whitespaces).isEmpty { body.removeFirst() }
            out.append(Entry(speaker: lines[s.name].trimmingCharacters(in: .whitespaces), time: s.date,
                             parts: [part(body.joined(separator: "\n"))]))
        }
        return out
    }

    static func part(_ content: String) -> Part {
        let c = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.contains("\n") {
            if c == "[图片]" { return .image(name: "") }
            if c.hasPrefix("[图片] ") { return .image(name: String(c.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
            if c.hasPrefix("[文件] ") { return .file(name: String(c.dropFirst(5)).trimmingCharacters(in: .whitespaces)) }
        }
        if c.hasPrefix("[链接]") {
            // 「[链接] 标题 网址」：网址在最后，中间没有空白
            let rest = String(c.dropFirst(4))
            let lastToken = rest.lastIndex(where: \.isWhitespace).map { rest.index(after: $0)..<rest.endIndex }
            let tail = lastToken.flatMap { r in rest[r].hasPrefix("https://") || rest[r].hasPrefix("http://") ? r : nil }
            if let r = tail ?? rest.range(of: "https://") ?? rest.range(of: "http://") {
                let url = String(rest[r.lowerBound...])
                if !url.contains(where: \.isWhitespace), URL(string: url)?.host != nil {
                    let title = rest[..<r.lowerBound].replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                    return .link(title: title, url: url)
                }
            }
        }
        return .text(c)
    }

    // MARK: 排序

    /// 消息自带的客户端编号里有发送顺序（到达顺序、服务器时间都会乱）：
    /// 电脑版结尾是 `…_xwechat_204`，手机版结尾是 `…_21_1796374536`（序号＋秒级时间）
    public static func orderKey(clientId: String) -> [Int]? {
        let toks = clientId.split(separator: "_").map(String.init)
        guard let last = toks.last, let n = Int(last) else { return nil }
        if last.count == 10, toks.count >= 2, let idx = Int(toks[toks.count - 2]) { return [n, idx] }
        return [0, n]
    }

    /// 全部带编号就按编号排，否则按服务器时间
    public static func sorted<T>(_ items: [T], clientId: (T) -> String, time: (T) -> Int) -> [T] {
        let keys = items.map { orderKey(clientId: clientId($0)) }
        if keys.allSatisfy({ $0 != nil }), Set(keys.map { $0!.count }).count == 1 {
            return zip(items, keys).sorted { a, b in a.1!.lexicographicallyPrecedes(b.1!) }.map(\.0)
        }
        return items.enumerated().sorted { a, b in
            let (x, y) = (time(a.element), time(b.element))
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: 拼成一篇

    public struct Built: Sendable {
        public var extraction: Extraction
        public var messages: Int
        public var images: Int
        public var files: Int
        public var missing: Int          // 没取到的图片/文件
    }

    /// 按顺序排好的消息 → 一篇。图片/文件消息依次填进前面文字里的占位；没有占位的排在最后。没有可存的内容返回 nil
    public static func build(_ incoming: [Incoming], capturedAt: Date) -> Built? {
        struct Slot { var entry: Int; var part: Int }
        var entries: [Entry] = []
        var payload: [Int: [Int: Data]] = [:]          // entry → part → 取回来的数据
        var failed: [Int: Set<Int>] = [:]
        var imageSlots: [Slot] = [], fileSlots: [Slot] = []
        var texts: [String] = []

        func put(_ slot: Slot, _ data: Data?) {
            if let data { payload[slot.entry, default: [:]][slot.part] = data } else { failed[slot.entry, default: []].insert(slot.part) }
        }
        for m in incoming {
            switch m.body {
            case .text(let t):
                let t = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !t.isEmpty else { continue }
                texts.append(t)
                let parsed = parse(t) ?? [Entry(speaker: nil, time: nil, parts: [.text(t)])]
                for e in parsed {
                    entries.append(e)
                    for (pi, p) in e.parts.enumerated() {
                        if case .image = p { imageSlots.append(Slot(entry: entries.count - 1, part: pi)) }
                        if case .file = p { fileSlots.append(Slot(entry: entries.count - 1, part: pi)) }
                    }
                }
            case .image(let data):
                if imageSlots.isEmpty {
                    entries.append(Entry(speaker: nil, time: nil, parts: [.image(name: "")]))
                    put(Slot(entry: entries.count - 1, part: 0), data)
                } else {
                    put(imageSlots.removeFirst(), data)
                }
            case .file(let name, let data):
                // 先按文件名对占位，对不上就按顺序
                let i = fileSlots.firstIndex { s in if case .file(let n) = entries[s.entry].parts[s.part] { return n == name } else { return false } }
                if let i {
                    put(fileSlots.remove(at: i), data)
                } else if !fileSlots.isEmpty {
                    put(fileSlots.removeFirst(), data)
                } else {
                    entries.append(Entry(speaker: nil, time: nil, parts: [.file(name: name)]))
                    put(Slot(entry: entries.count - 1, part: 0), data)
                }
            case .other:
                continue
            }
        }
        guard !entries.isEmpty else { return nil }

        var blocks: [Block] = []
        var attachments: [(path: String, data: Data)] = []
        var nImages = 0, nFiles = 0, missing = 0
        let sameDay = Set(entries.compactMap(\.time).map { Calendar.current.startOfDay(for: $0) }).count <= 1
        for (ei, e) in entries.enumerated() {
            if let who = e.speaker {
                var b = Block.paragraph([Inline(who, bold: true)] + (e.time.map { [Inline("  " + timeLabel($0, short: sameDay))] } ?? []))
                b.role = "speaker"
                blocks.append(b)
            }
            for (pi, p) in e.parts.enumerated() {
                switch p {
                case .text(let t):
                    blocks.append(.paragraph(linkified(t)))
                case .link(let title, let url):
                    blocks.append(.embed(EmbedRef(url: url, title: title.isEmpty ? nil : title, author: nil, text: URL(string: url)?.host)))
                case .image(let name):
                    if let data = payload[ei]?[pi] {
                        nImages += 1
                        let path = String(format: "images/c%02d.", nImages) + (ImageFetcher.sniffExt(data) ?? "jpg")
                        attachments.append((path, data))
                        blocks.append(.image(ImageRef(url: "", file: path)))
                    } else {
                        // 占位还在但图片消息没来（没等到、或没取下来）
                        missing += 1
                        blocks.append(.paragraph([Inline(name.isEmpty ? "[图片没取到]" : "[图片没取到] \(name)")]))
                    }
                case .file(let name):
                    if let data = payload[ei]?[pi] {
                        nFiles += 1
                        let path = String(format: "files/%02d-", nFiles) + safeFileName(name)
                        attachments.append((path, data))
                        var b = Block.paragraph([Inline("📎 \(name)（\(sizeLabel(data.count))）")])
                        b.file = FileRef(name: name, file: path, size: data.count)
                        blocks.append(b)
                    } else {
                        missing += 1
                        blocks.append(.paragraph([Inline("[文件没取到] \(name)")]))
                    }
                }
            }
        }

        let key = "wxchat:" + Capture.hash(incoming.map(\.id).joined(separator: ","))
        let speakers = entries.compactMap(\.speaker).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        var art = Article(id: Capture.hash(key), canonicalId: key, aliases: [], source: .clip, url: "", capturedURL: "",
                          title: title(entries), author: speakers.isEmpty ? nil : speakers.prefix(3).joined(separator: "、") + (speakers.count > 3 ? " 等" : ""),
                          authorHandle: nil, authorURL: nil, publishedAt: entries.compactMap(\.time).first, capturedAt: capturedAt,
                          cover: nil, summary: nil, blocks: blocks, extractor: extractor,
                          stats: ArticleStats(chars: 0, images: 0, imagesSaved: 0, videos: 0))
        art.recomputeStats()
        var ex = Extraction(article: art, rawSnapshots: [("source.txt", Data(texts.joined(separator: "\n\n").utf8))], imageReferer: nil)
        ex.attachments = attachments
        return Built(extraction: ex, messages: entries.count, images: nImages, files: nFiles, missing: missing)
    }

    /// 标题：第一段文字的第一行；没有文字就用链接标题；再没有就按内容叫
    static func title(_ entries: [Entry]) -> String {
        let parts = entries.flatMap(\.parts)
        for p in parts {
            guard case .text(let t) = p else { continue }
            // 网址不进标题（光是一个网址的那条跳过）
            let first = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
            let ns = first as NSString
            var line = ""
            var pos = 0
            for m in Capture.webLinks(in: first) where m.explicit && m.range.location >= pos {
                line += ns.substring(with: NSRange(location: pos, length: m.range.location - pos))
                pos = m.range.location + m.range.length
            }
            line += ns.substring(from: pos)
            line = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if line.count >= 2 { return line.count <= 40 ? line : String(line.prefix(38)) + "…" }
        }
        for p in parts { if case .link(let t, _) = p, !t.isEmpty { return t.count <= 40 ? t : String(t.prefix(38)) + "…" } }
        for p in parts { if case .file(let n) = p, !n.isEmpty { return n } }
        return entries.contains { $0.speaker != nil } ? "微信聊天记录" : "微信图片"
    }

    /// 文字里的网址变成可点的链接
    static func linkified(_ t: String) -> [Inline] {
        let ns = t as NSString
        var out: [Inline] = []
        var pos = 0
        for m in Capture.webLinks(in: t) where m.explicit && m.range.location >= pos {
            if m.range.location > pos { out.append(Inline(ns.substring(with: NSRange(location: pos, length: m.range.location - pos)))) }
            out.append(Inline(ns.substring(with: m.range), link: m.url.absoluteString))
            pos = m.range.location + m.range.length
        }
        if pos < ns.length { out.append(Inline(ns.substring(from: pos))) }
        return out.isEmpty ? [Inline(t)] : out
    }

    static func timeLabel(_ d: Date, short: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = short ? "HH:mm" : "MM-dd HH:mm"
        return f.string(from: d)
    }

    public static func sizeLabel(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }

    /// 文件名里不能当路径用的字符换掉；太长的截短但保住扩展名
    static func safeFileName(_ name: String) -> String {
        var s = String(name.unicodeScalars.map { u -> Character in
            (u.value < 0x20 || "/\\:".unicodeScalars.contains(u)) ? "_" : Character(u)
        })
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { return "file" }
        if s.count > 80 {
            let ext = (s as NSString).pathExtension
            s = String(s.prefix(70)) + (ext.isEmpty || ext.count > 8 ? "" : "." + ext)
        }
        return s
    }
}
