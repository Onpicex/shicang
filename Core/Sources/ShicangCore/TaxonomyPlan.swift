import Foundation

// MARK: 让 AI 重新规划分类表：读全部文章的标题和摘要，提一份新的分类表；用户确认（可改）后写入，再全部重新分类

public struct TaxonomyPlan: Sendable, Equatable {
    public struct Item: Sendable, Equatable, Identifiable {
        public var key: String                 // 界面用的临时编号
        public var keepId: String?             // 沿用哪个现有分类（改名也算沿用）；nil＝新增
        public var oldName: String?            // 沿用时原来的名字
        public var name: String
        public var note: String
        public var id: String { key }
        public init(key: String = UUID().uuidString, keepId: String? = nil, oldName: String? = nil, name: String, note: String) {
            self.key = key; self.keepId = keepId; self.oldName = oldName; self.name = name; self.note = note
        }
        public var isNew: Bool { keepId == nil }
        public var renamed: Bool { keepId != nil && oldName != nil && oldName != name }
    }

    public struct Removal: Sendable, Equatable, Identifiable {
        public var id: String                  // 被去掉的现有分类
        public var name: String
        public var into: String?               // 并入哪一项（Item.key）；nil＝并入「其他」
        public init(id: String, name: String, into: String?) { self.id = id; self.name = name; self.into = into }
    }

    public var items: [Item]                   // 不含「其他」（它始终保留在最后）
    public var removals: [Removal]
    public var reason: String
    public var model: String = ""

    public init(items: [Item], removals: [Removal], reason: String, model: String = "") {
        self.items = items; self.removals = removals; self.reason = reason; self.model = model
    }

    /// 用户在预览里删掉一行：沿用的分类变成「去掉」，并入它的改并入「其他」
    public mutating func remove(_ key: String) {
        guard let i = items.firstIndex(where: { $0.key == key }) else { return }
        let it = items.remove(at: i)
        for j in removals.indices where removals[j].into == key { removals[j].into = nil }
        if let id = it.keepId { removals.append(Removal(id: id, name: it.oldName ?? it.name, into: nil)) }
    }

    /// 检查能不能采用；返回问题说明，nil＝可以
    public func problem() -> String? {
        let names = items.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        if names.isEmpty { return "至少要有一个分类" }
        if names.contains(where: \.isEmpty) { return "有分类还没起名字" }
        if names.contains("其他") { return "「其他」会自动保留，不用再写一个" }
        if let dup = Dictionary(grouping: names, by: { $0 }).first(where: { $0.value.count > 1 })?.key { return "有两个分类都叫「\(dup)」" }
        return nil
    }
}

public enum TaxonomyPlanner {
    public static let articleLimit = 400

    public struct Built: Sendable {
        public var system: String
        public var user: String
        public var schemaJSON: Data
        public var formatHint: String
    }

    static let formatHint = """
    输出格式：只输出一个 JSON 对象，不要任何解释、不要代码块：
    {"categories": [{"name": "分类名", "note": "边界说明", "continues": "沿用的现有分类名，新增的留空"}], "merged": [{"old": "去掉的现有分类名", "into": "并入的新分类名"}], "reason": "两三句话说明这样分的理由"}
    """

    public static func build(articles: [ArticleSummary], taxonomy t: Taxonomy) -> Built {
        let active = t.active.filter { $0.id != Taxonomy.otherId }
        var counts: [String: Int] = [:]
        for a in articles { counts[a.categoryId ?? "", default: 0] += 1 }
        let current = active.map { c in "  - \(c.name)（\(counts[c.id] ?? 0) 篇）" + ((c.note ?? "").isEmpty ? "" : "：\(c.note!)") }.joined(separator: "\n")
        var system = """
        你是个人文章收藏库的整理助手。下面是这个库现在的分类表，和库里全部文章的标题、摘要。请根据实际收藏的内容，重新规划一份一级分类表。

        要求：
        - 分类要贴合这些文章实际在讲什么，让每篇都有明确的去处；相近主题放一起，差别大的分开。
        - 总数 6 到 14 个。一个分类下的文章超过全部的四分之一、而且能看出两三个不同主题时，拆开；不到 3 篇的小类并进相近的分类，除非它明显自成一类而且以后还会再收。
        - 现有分类合理的就保留（continues 填它现在的名字，可以顺手改个更准的名字）；不要为了改而改。
        - name：简短的中文名词短语，不超过 10 个字。
        - note：一句话写清边界——收什么、不收什么、和相邻分类怎么区分。之后给文章归类的 AI 只看得到 name 和 note，所以要写得能据此判断。
        - 去掉的现有分类写进 merged，说明它的文章主要并进哪个新分类。
        - 不要输出「其他」，它会自动保留在最后。
        - reason：两三句话，说明主要改了什么、为什么。

        现在的分类表：
        \(current.isEmpty ? "  （还没有分类）" : current)
          - 其他（\(counts[Taxonomy.otherId] ?? 0) 篇）
        """
        let fixes = t.corrections.suffix(12)
        if !fixes.isEmpty {
            system += "\n\n用户手动改过这些文章的分类，说明他希望这样区分：\n"
            system += fixes.map { c in "- 《\(c.title.prefix(40))》→ \(c.to)" + (c.from.map { "（原先在「\($0)」）" } ?? "") }.joined(separator: "\n")
        }
        let list = articles.prefix(articleLimit).enumerated().map { i, a -> String in
            let cat = t.name(a.categoryId) ?? "未分类"
            let sum = (a.ai?.summary ?? a.excerpt).replacingOccurrences(of: "\n", with: " ")
            let first = sum.split(separator: "。").first.map(String.init) ?? sum
            let tags = a.tags.prefix(5).joined(separator: "、")
            return "\(i + 1). 《\(a.title.prefix(60))》［\(cat)］\(tags.isEmpty ? "" : " 标签：\(tags)。")\(first.prefix(90))"
        }.joined(separator: "\n")
        let user = "库里共 \(articles.count) 篇" + (articles.count > articleLimit ? "，下面是最近收藏的 \(articleLimit) 篇" : "") + "：\n\n" + list
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "categories": ["type": "array", "items": [
                    "type": "object",
                    "properties": ["name": ["type": "string"], "note": ["type": "string"], "continues": ["type": "string"]],
                    "required": ["name", "note", "continues"], "additionalProperties": false,
                ]],
                "merged": ["type": "array", "items": [
                    "type": "object",
                    "properties": ["old": ["type": "string"], "into": ["type": "string"]],
                    "required": ["old", "into"], "additionalProperties": false,
                ]],
                "reason": ["type": "string"],
            ],
            "required": ["categories", "merged", "reason"], "additionalProperties": false,
        ]
        let schemaJSON = (try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys])) ?? Data()
        return Built(system: system, user: user, schemaJSON: schemaJSON, formatHint: formatHint)
    }

    /// 模型输出 → 方案。沿用关系按现有分类名对上；一个现有分类只能被沿用一次；没被沿用的＝去掉
    public static func parse(_ text: String, taxonomy t: Taxonomy, model: String = "") throws -> TaxonomyPlan {
        struct Raw: Decodable {
            struct Cat: Decodable { var name: String; var note: String?; var continues: String? }
            struct Merge: Decodable { var old: String; var into: String }
            var categories: [Cat]; var merged: [Merge]?; var reason: String?
        }
        guard let d = ClassifyPrompt.extractJSON(text).data(using: .utf8), let raw = try? JSONDecoder().decode(Raw.self, from: d) else {
            throw AIError.badResponse("不是约定的 JSON：\(text.prefix(80))")
        }
        func clean(_ s: String?) -> String { (s ?? "").trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "「」《》\"'"))) }
        let active = t.active.filter { $0.id != Taxonomy.otherId }
        var claimed = Set<String>()
        var items: [TaxonomyPlan.Item] = []
        var seen = Set<String>()
        for (n, c) in raw.categories.enumerated() {
            let name = clean(c.name)
            guard !name.isEmpty, name != "其他", seen.insert(name).inserted else { continue }
            let from = clean(c.continues)
            let old = active.first { $0.name == from && !claimed.contains($0.id) } ?? active.first { $0.name == name && !claimed.contains($0.id) }
            if let old { claimed.insert(old.id) }
            items.append(.init(key: "p\(n)", keepId: old?.id, oldName: old?.name, name: name,
                               note: (c.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)))      // 说明里的引号要留着
        }
        guard !items.isEmpty else { throw AIError.badResponse("没有给出分类") }
        let merges = (raw.merged ?? []).reduce(into: [String: String]()) { $0[clean($1.old)] = clean($1.into) }
        let removals = active.filter { !claimed.contains($0.id) }.map { c -> TaxonomyPlan.Removal in
            // 并入的目标：模型可能写新名字，也可能写它改名前的旧名字
            let target = merges[c.name].flatMap { n in items.first { $0.name == n } ?? items.first { $0.oldName == n } }
            return .init(id: c.id, name: c.name, into: target?.key)
        }
        return TaxonomyPlan(items: items, removals: removals, reason: (raw.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines), model: model)
    }

    /// 向 AI 要一份方案（按模型链依次试）
    public static func propose(articles: [ArticleSummary], taxonomy t: Taxonomy, client: AIClient, models: [String]? = nil) async throws -> TaxonomyPlan {
        let chain = models ?? client.config.modelChain
        guard !chain.isEmpty else { throw AIError.config("没填模型") }
        let p = build(articles: articles, taxonomy: t)
        var last: AIError = .config("没填模型")
        for model in chain {
            do {
                let r = try await client.call(model: model, system: p.system, user: p.user, schemaJSON: p.schemaJSON,
                                              schemaName: "taxonomy", formatHint: p.formatHint, maxTokens: 4000)
                return try parse(r.text, taxonomy: t, model: r.model)
            } catch let e as AIError {
                switch e {
                case .unauthorized, .config, .unreachable: throw e
                default: last = e
                }
            }
        }
        throw last
    }

    /// 方案 → 新的分类表（顺序：方案里的顺序、「其他」、停用的）。沿用的保留 id，新增的发新 id，去掉的标记停用并指向并入的分类
    public static func apply(_ plan: TaxonomyPlan, to cats: [Category], now: Date = Date(), newId: () -> String = TaxonomyStore.newCategoryId) -> [Category] {
        var byId = Dictionary(cats.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Category] = []
        var idForKey: [String: String] = [:]
        for it in plan.items {
            let name = it.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let note = it.note.trimmingCharacters(in: .whitespacesAndNewlines)
            var c: Category
            if let id = it.keepId, let old = byId.removeValue(forKey: id) {
                c = old
                c.name = name; c.note = note.isEmpty ? nil : note
                c.retired = nil; c.mergedInto = nil
            } else {
                c = Category(id: newId(), name: name, note: note.isEmpty ? nil : note)
            }
            c.updatedAt = now
            idForKey[it.key] = c.id
            out.append(c)
        }
        var other = byId.removeValue(forKey: Taxonomy.otherId) ?? Category(id: Taxonomy.otherId, name: "其他")
        other.retired = nil; other.mergedInto = nil
        out.append(other)
        let targets = Dictionary(plan.removals.map { ($0.id, $0.into.flatMap { idForKey[$0] } ?? Taxonomy.otherId) }, uniquingKeysWith: { a, _ in a })
        for old in cats where byId[old.id] != nil {      // 剩下的：原来就停用的照旧；刚去掉的标记停用
            var c = old
            if c.isActive {
                c.retired = true
                c.mergedInto = targets[c.id] ?? Taxonomy.otherId
                c.updatedAt = now
            }
            out.append(c)
        }
        return out
    }
}
