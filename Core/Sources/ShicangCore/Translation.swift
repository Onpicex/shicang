import Foundation

// MARK: 翻译：外文文章手动点「翻译」→ 用当前 AI 平台译成中文，译文存在文章文件夹里（translation.json），下次直接用

/// 一篇文章的中文译文。blocks 和原文一一对应（图片、代码、视频原样保留），阅读器整篇换着显示。
public struct Translation: Codable, Sendable {
    public var schema: Int = 1
    public var lang: String = "zh"
    /// 翻译时原文的指纹：原文重新解析后变了，这份译文就不再用
    public var sourceHash: String
    public var title: String
    public var blocks: [Block]
    public var model: String
    public var at: Date
    /// 没译出来、保留原文的段数
    public var untranslated: Int?
}

public enum TranslationStore {
    public static let fileName = "translation.json"

    /// 读译文；原文变了（指纹对不上）就当没有
    public static func load(dir: URL, for a: Article? = nil) -> Translation? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(fileName)),
              let t = try? Coders.decoder.decode(Translation.self, from: d) else { return nil }
        if let a, t.sourceHash != Translator.sourceHash(a) { return nil }
        return t
    }

    public static func write(_ t: Translation, dir: URL) throws {
        try Coders.encoder.encode(t).write(to: dir.appendingPathComponent(fileName), options: .atomic)
    }

    /// 把译文套到原文上：标题和正文换成中文，其余（来源、图片、作者）不变
    public static func apply(_ t: Translation, to a: Article) -> Article {
        var out = a
        out.title = t.title
        out.blocks = t.blocks
        return out
    }
}

public enum Translator {
    // MARK: 要不要翻译

    /// 正文主要不是中文（汉字不到两成）就值得翻译；太短的不算
    public static func needsTranslation(_ a: Article) -> Bool {
        var han = 0, other = 0
        let text = a.title + "\n" + a.blocks.filter { $0.type != .code }.map(\.plainText).joined(separator: "\n")
        for u in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) { han += 1 }
            else if u.properties.isAlphabetic { other += 1 }
        }
        return other >= 40 && Double(han) < Double(han + other) * 0.2
    }

    public static func sourceHash(_ a: Article) -> String {
        Capture.hash(a.title + "\u{1}" + a.blocks.map { "\($0.type.rawValue):\($0.plainText)" }.joined(separator: "\u{1}"))
    }

    // MARK: 行内格式 ↔ 带标记的文字

    /// 一段的行内格式变成带编号标记的文字：`普通 <x1>加粗或链接</x1> 普通`。只有一种格式贯穿全段时不加标记。
    static func encode(_ xs: [Inline]) -> String {
        if xs.count == 1 { return xs[0].text }
        return xs.enumerated().map { i, x in plain(x) ? x.text : "<x\(i)>\(x.text)</x\(i)>" }.joined()
    }

    static func plain(_ x: Inline) -> Bool { x.bold == nil && x.italic == nil && x.code == nil && x.strike == nil && x.link == nil }

    /// 译文 → 行内格式：标记里的文字沿用原文那一段的格式（加粗、链接…）；行内代码用原文不用译文；标记坏了就当普通文字
    static func decode(_ s: String, original xs: [Inline]) -> [Inline] {
        if xs.count == 1 {
            var x = xs[0]
            x.text = x.code == true ? xs[0].text : strip(s)
            return [x]
        }
        var out: [Inline] = []
        var rest = Substring(s)
        func push(_ t: Substring) { if !t.isEmpty { out.append(Inline(strip(String(t)))) } }
        while let m = try? #/<x(\d+)>(.*?)<\/x\1>/#.dotMatchesNewlines().firstMatch(in: rest) {
            push(rest[..<m.range.lowerBound])
            if let i = Int(m.1), xs.indices.contains(i), !plain(xs[i]) {
                var x = xs[i]
                x.text = x.code == true ? xs[i].text : String(m.2)
                if !x.text.isEmpty { out.append(x) }
            } else {
                push(m.2)
            }
            rest = rest[m.range.upperBound...]
        }
        push(rest)
        return out.isEmpty ? [Inline(strip(s))] : out
    }

    /// 没配上对的残留标记去掉
    static func strip(_ s: String) -> String { s.replacing(#/<\/?x\d+>/#, with: "") }

    // MARK: 拆成要翻译的小段

    enum Slot: Equatable {
        case title
        case inlines(block: Int)
        case cell(block: Int, row: Int, col: Int)
        case embedTitle(block: Int)
        case embedText(block: Int)
    }

    struct Segment { var slot: Slot; var text: String }

    static func hasLetters(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isAlphabetic } }

    static func segments(_ a: Article) -> [Segment] {
        var out: [Segment] = [Segment(slot: .title, text: a.title)]
        for (i, b) in a.blocks.enumerated() {
            switch b.type {
            case .heading, .paragraph, .quote, .listItem:
                guard b.role == nil, b.file == nil, let xs = b.inlines, !xs.isEmpty else { continue }
                // 整段只是代码或网址的不翻
                guard xs.contains(where: { $0.code != true && hasLetters($0.text) && $0.link != $0.text }) else { continue }
                out.append(Segment(slot: .inlines(block: i), text: encode(xs)))
            case .table:
                for (r, row) in (b.rows ?? []).enumerated() {
                    for (c, cell) in row.enumerated() where hasLetters(cell) { out.append(Segment(slot: .cell(block: i, row: r, col: c), text: cell)) }
                }
            case .embed:
                if let t = b.embed?.title, hasLetters(t) { out.append(Segment(slot: .embedTitle(block: i), text: t)) }
                if let t = b.embed?.text, hasLetters(t), t.contains(" ") { out.append(Segment(slot: .embedText(block: i), text: t)) }
            case .code, .image, .video, .divider:
                continue
            }
        }
        return out
    }

    /// 按字数切成几批（一批一次请求）
    static func batches(_ segs: [Segment], limit: Int = 3500, maxItems: Int = 40) -> [[Int]] {
        var out: [[Int]] = []
        var cur: [Int] = []
        var size = 0
        for (i, s) in segs.enumerated() {
            if !cur.isEmpty, size + s.text.count > limit || cur.count >= maxItems { out.append(cur); cur = []; size = 0 }
            cur.append(i)
            size += s.text.count
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // MARK: 提示词

    static let system = """
    你是专业译者。把收到的每一段文字翻译成简体中文，输出 JSON。

    - 输入是一个 JSON 数组，每项有编号 i 和原文 t；它们来自同一篇文章，按原文顺序排列，翻译时照顾上下文。
    - 每一项都要译，输出里的 i 和输入一一对应，不合并、不拆分、不漏项。
    - 译文要准确、通顺，像中文作者写的；不要加解释、译注或原文里没有的内容。
    - 形如 <x3>……</x3> 的标记表示这段文字带格式（加粗、链接、行内代码）。标记原样保留、编号不变，只翻译标记里面的文字；可以按中文语序调整标记的位置。
    - 这些不翻译，保留原样：代码、命令、文件路径、网址、@账号、#话题、产品名和公司名、人名、通用的英文缩写（API、LLM、GPU 等）。
    - 已经是中文的段落原样返回。
    """

    static let formatHint = """
    输出格式：只输出一个 JSON 对象，不要任何解释、不要代码块：
    {"items": [{"i": 0, "t": "译文"}, {"i": 1, "t": "译文"}]}
    """

    static let schemaJSON: Data = {
        let schema: [String: Any] = [
            "type": "object",
            "properties": ["items": ["type": "array", "items": [
                "type": "object",
                "properties": ["i": ["type": "integer"], "t": ["type": "string"]],
                "required": ["i", "t"], "additionalProperties": false,
            ]]],
            "required": ["items"], "additionalProperties": false,
        ]
        return (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])) ?? Data()
    }()

    static func userMessage(_ items: [(Int, String)]) -> String {
        let arr = items.map { ["i": $0.0, "t": $0.1] as [String: Any] }
        let d = (try? JSONSerialization.data(withJSONObject: arr, options: [.withoutEscapingSlashes])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    static func parse(_ text: String) -> [Int: String] {
        struct Raw: Decodable { struct Item: Decodable { var i: Int; var t: String }; var items: [Item] }
        guard let d = ClassifyPrompt.extractJSON(text).data(using: .utf8), let raw = try? JSONDecoder().decode(Raw.self, from: d) else { return [:] }
        return raw.items.reduce(into: [:]) { $0[$1.i] = $1.t }
    }

    // MARK: 翻译

    /// 一批：要到译文为止；漏掉的项再单独要一次
    static func translateBatch(_ items: [(Int, String)], client: AIClient, models: [String]) async throws -> (out: [Int: String], model: String) {
        var out: [Int: String] = [:]
        var used = ""
        var lastError: AIError = .config("没填模型")
        var todo = items
        for attempt in 0..<2 {
            guard !todo.isEmpty else { break }
            var got = false
            for model in models {
                do {
                    let r = try await client.call(model: model, system: system, user: userMessage(todo), schemaJSON: schemaJSON,
                                                  schemaName: "translation", formatHint: formatHint, maxTokens: 8000)
                    let parsed = parse(r.text)
                    guard !parsed.isEmpty else { throw AIError.badResponse("不是约定的 JSON：\(r.text.prefix(60))") }
                    for (i, _) in todo { if let t = parsed[i], !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out[i] = t } }
                    used = r.model
                    got = true
                    break
                } catch let e as AIError {
                    switch e {
                    case .unauthorized, .config, .unreachable: throw e
                    default: lastError = e
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastError = .badResponse(error.localizedDescription)
                }
            }
            if !got, attempt == 0, out.isEmpty { throw lastError }
            todo = todo.filter { out[$0.0] == nil }
        }
        return (out, used)
    }

    /// 整篇翻译。progress(已完成批数, 总批数)。一段都没译出来才算失败；个别段没译出来保留原文并记数。
    public static func translate(_ a: Article, client: AIClient, models: [String]? = nil, parallel: Int = 3,
                                 progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Translation {
        let chain = models ?? client.config.modelChain
        guard !chain.isEmpty else { throw AIError.config("没填模型") }
        let segs = segments(a)
        let groups = batches(segs)
        progress?(0, groups.count)
        var results: [Int: String] = [:]
        var model = ""
        var done = 0
        try await withThrowingTaskGroup(of: (out: [Int: String], model: String).self) { group in
            var next = 0
            func add() {
                guard next < groups.count else { return }
                let items = groups[next].map { ($0, segs[$0].text) }
                next += 1
                group.addTask { try await translateBatch(items, client: client, models: chain) }
            }
            for _ in 0..<max(1, parallel) { add() }
            while let r = try await group.next() {
                results.merge(r.out) { $1 }
                if !r.model.isEmpty { model = r.model }
                done += 1
                progress?(done, groups.count)
                add()
            }
        }
        guard !results.isEmpty else { throw AIError.badResponse("没有拿到译文") }

        var blocks = a.blocks
        var title = a.title
        for (i, s) in segs.enumerated() {
            guard let t = results[i] else { continue }
            switch s.slot {
            case .title: title = strip(t).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            case .inlines(let b): blocks[b].inlines = decode(t, original: a.blocks[b].inlines ?? [])
            case .cell(let b, let r, let c): blocks[b].rows?[r][c] = strip(t)
            case .embedTitle(let b): blocks[b].embed?.title = strip(t)
            case .embedText(let b): blocks[b].embed?.text = strip(t)
            }
        }
        let missing = segs.count - results.count
        return Translation(sourceHash: sourceHash(a), title: title.isEmpty ? a.title : title, blocks: blocks,
                           model: model, at: Date(), untranslated: missing > 0 ? missing : nil)
    }
}
