import Testing
import Foundation
@testable import ShicangCore

private func article(_ title: String, _ blocks: [Block]) -> Article {
    var a = Article(id: "00000000000000aa", canonicalId: "t:1", aliases: [], source: .web, url: "https://example.com/a", capturedURL: "",
                    title: title, author: nil, capturedAt: Date(timeIntervalSince1970: 0), blocks: blocks, extractor: "t",
                    stats: ArticleStats(chars: 0, images: 0, imagesSaved: 0, videos: 0))
    a.recomputeStats()
    return a
}

@Suite struct TranslationTests {
    @Test func detectsForeignText() {
        let en = article("How to ship faster", [.paragraph([Inline("Shipping is a habit. You build it by cutting scope until the thing fits in a week.")])])
        let zh = article("怎样更快发布", [.paragraph([Inline("发布是一种习惯，用 Claude Code 和 Tailscale 也一样，把范围砍到一周能做完。")])])
        let mixed = article("Tailscale 教程", [.paragraph([Inline("装好 Tailscale 之后执行下面的命令就能连上另一台机器了，非常方便。")]), .code("tailscale up --ssh --accept-routes --advertise-exit-node")])
        let short = article("ok", [.paragraph([Inline("gm")])])
        #expect(Translator.needsTranslation(en))
        #expect(!Translator.needsTranslation(zh))
        #expect(!Translator.needsTranslation(mixed))       // 代码不算进去
        #expect(!Translator.needsTranslation(short))
    }

    @Test func marksRoundTrip() {
        let xs = [Inline("Read "), Inline("the docs", link: "https://example.com/d"), Inline(" and run "), Inline("make test", code: true), Inline(" twice", bold: true)]
        let enc = Translator.encode(xs)
        #expect(enc == "Read <x1>the docs</x1> and run <x3>make test</x3><x4> twice</x4>")
        // 译文里调了顺序；行内代码即使被改了也用原文
        let out = Translator.decode("先运行两次 <x3>make 测试</x3>，<x4>再</x4>读<x1>文档</x1>", original: xs)
        #expect(out.map(\.text) == ["先运行两次 ", "make test", "，", "再", "读", "文档"])
        #expect(out[1].code == true && out[3].bold == true && out[5].link == "https://example.com/d")
        #expect(out[0].bold == nil && out[0].link == nil)
        // 标记坏了：当普通文字，残留标记去掉
        let broken = Translator.decode("读<x1>文档 和 <x9>别的</x9>", original: xs)
        #expect(broken.map(\.text).joined() == "读文档 和 别的" && broken.allSatisfy { $0.link == nil })
        // 整段只有一种格式：不加标记，格式保留
        let one = [Inline("Important", bold: true)]
        #expect(Translator.encode(one) == "Important")
        #expect(Translator.decode("重要", original: one) == [Inline("重要", bold: true)])
    }

    @Test func segmentsSkipCodeAndLinks() {
        var who = Block.paragraph([Inline("Alice", bold: true), Inline("  10:00")]); who.role = "speaker"
        let a = article("Title here", [
            .heading(2, [Inline("Setup")]),
            .code("brew install foo"),
            .paragraph([Inline("https://example.com/x", link: "https://example.com/x")]),
            .paragraph([Inline("12345")]),
            who,
            .table([["Name", "42"], ["Speed", "fast"]], header: true),
            .image(ImageRef(url: "https://example.com/i.png", file: "images/01.png")),
            .embed(EmbedRef(url: "https://example.com/e", title: "A linked post", author: "Bob", text: "example.com")),
        ])
        let segs = Translator.segments(a)
        #expect(segs.map(\.slot) == [.title, .inlines(block: 0), .cell(block: 5, row: 0, col: 0), .cell(block: 5, row: 1, col: 0),
                                     .cell(block: 5, row: 1, col: 1), .embedTitle(block: 7)])
        #expect(Translator.batches(segs, limit: 12).count >= 3)
        #expect(Translator.batches(segs, limit: 5000) == [[0, 1, 2, 3, 4, 5]])
    }

    /// 假 AI：每段前面加「译」，可以指定漏掉哪些编号
    static func fakeTranslator(host: String, drop: Set<Int> = []) {
        MockAI.on(host) { _, _, body in
            let msgs = body["messages"] as? [[String: Any]] ?? []
            let user = msgs.last?["content"] as? String ?? ""
            let arr = (user.firstIndex(of: "[").flatMap { i in user.lastIndex(of: "]").map { String(user[i...$0]) } } ?? "[]")
            let items = (try? JSONSerialization.jsonObject(with: Data(arr.utf8)) as? [[String: Any]]) ?? []
            let out = items.compactMap { it -> [String: Any]? in
                guard let i = it["i"] as? Int, let t = it["t"] as? String, !drop.contains(i) else { return nil }
                return ["i": i, "t": "译" + t]
            }
            let json = String(decoding: try! JSONSerialization.data(withJSONObject: ["items": out]), as: UTF8.self)
            return (200, MockAI.chat(json, model: "tr-1"))
        }
    }

    @Test func translatesWholeArticleAndStores() async throws {
        Self.fakeTranslator(host: "tr.mock")
        let c = AIClient(config: AIConfig(preset: AIPreset.find("openai"), baseURL: "https://tr.mock/v1", model: "tr-1", apiKey: "k"))!
        let a = article("Ship it", [
            .paragraph([Inline("Read "), Inline("the docs", link: "https://example.com/d"), Inline(" first.")]),
            .code("make test"),
            .listItem(ordered: false, depth: 0, [Inline("Small steps")]),
            .image(ImageRef(url: "https://example.com/i.png", file: "images/01.png")),
        ])
        let t = try await Translator.translate(a, client: c)
        #expect(t.title == "译Ship it" && t.model == "tr-1" && t.untranslated == nil)
        #expect(t.blocks.count == 4)
        #expect(t.blocks[0].inlines?.map(\.text) == ["译Read ", "the docs", " first."])
        #expect(t.blocks[0].inlines?[1].link == "https://example.com/d")
        #expect(t.blocks[1].text == "make test" && t.blocks[3].image?.file == "images/01.png")
        #expect(t.blocks[2].inlines?.first?.text == "译Small steps" && t.blocks[2].type == .listItem)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sc-tr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try TranslationStore.write(t, dir: dir)
        #expect(TranslationStore.load(dir: dir, for: a)?.title == "译Ship it")
        // 原文变了（重新解析过）：旧译文不再用
        var changed = a
        changed.blocks.append(.paragraph([Inline("One more paragraph")]))
        #expect(TranslationStore.load(dir: dir, for: changed) == nil)

        let html = ReaderHTML.render(a, translation: t)
        #expect(html.contains("<h1>译Ship it</h1>") && html.contains("AI 翻译 · tr-1") && html.contains("make test"))
        #expect(html.contains("<a href=\"https://example.com/d\">the docs</a>"))
        #expect(!ReaderHTML.render(a).contains("AI 翻译"))
    }

    @Test func missingItemsRetriedThenKeptOriginal() async throws {
        Self.fakeTranslator(host: "trdrop.mock", drop: [2])
        let c = AIClient(config: AIConfig(preset: AIPreset.find("openai"), baseURL: "https://trdrop.mock/v1", model: "tr-1", apiKey: "k"))!
        let a = article("Title", [.paragraph([Inline("First paragraph")]), .paragraph([Inline("Second paragraph")])])
        let t = try await Translator.translate(a, client: c)
        #expect(t.blocks[0].inlines?.first?.text == "译First paragraph")
        #expect(t.blocks[1].inlines?.first?.text == "Second paragraph")       // 两次都没给：保留原文
        #expect(t.untranslated == 1)
        #expect(MockAI.requests("trdrop.mock").count == 2)                   // 漏的那项单独再要了一次
    }

    @Test func failureThrows() async {
        MockAI.on("trbad.mock") { _, _, _ in (401, #"{"error":{"message":"bad key"}}"#) }
        let c = AIClient(config: AIConfig(preset: AIPreset.find("openai"), baseURL: "https://trbad.mock/v1", model: "m", apiKey: "k"))!
        let a = article("Title", [.paragraph([Inline("First paragraph")])])
        await #expect(throws: AIError.self) { _ = try await Translator.translate(a, client: c) }
    }
}

@Suite struct TaxonomyPlanTests {
    static let tax = Taxonomy(categories: [
        Category(id: "ai", name: "AI 与大模型"), Category(id: "dev", name: "编程与开发"), Category(id: "tools", name: "网络与效率工具"),
        Category(id: "old", name: "旧分类"), Category(id: "other", name: "其他"),
    ].map { c in var c = c; if c.id == "old" { c.retired = true; c.mergedInto = "other" }; return c })

    static let reply = #"""
    好的，方案如下：{"categories":[
      {"name":"AI 协作与提示词","note":"怎么用好模型","continues":"AI 与大模型"},
      {"name":"网络与效率工具","note":"代理、远程；买号归「账号与订阅」","continues":""},
      {"name":"账号与订阅","note":"买号、省钱","continues":""},
      {"name":"其他","note":"","continues":"其他"},
      {"name":"账号与订阅","note":"重复的","continues":""}],
     "merged":[{"old":"编程与开发","into":"「AI 协作与提示词」"}],
     "reason":"拆出账号类。"}
    """#

    @Test func parsesPlan() throws {
        let p = try TaxonomyPlanner.parse(Self.reply, taxonomy: Self.tax, model: "m1")
        #expect(p.items.map(\.name) == ["AI 协作与提示词", "网络与效率工具", "账号与订阅"])      // 「其他」和重名的去掉
        #expect(p.items.map(\.keepId) == ["ai", "tools", nil])                                // 名字没变的自动算沿用
        #expect(p.items[0].renamed && !p.items[1].renamed && p.items[2].isNew)
        #expect(p.items[1].note == "代理、远程；买号归「账号与订阅」")
        #expect(p.removals.map(\.id) == ["dev"] && p.removals[0].into == p.items[0].key)
        #expect(p.reason == "拆出账号类。" && p.model == "m1" && p.problem() == nil)
        // 并入目标写的是改名前的旧名字也认
        let byOld = try TaxonomyPlanner.parse(Self.reply.replacingOccurrences(of: "「AI 协作与提示词」", with: "AI 与大模型"), taxonomy: Self.tax)
        #expect(byOld.removals[0].into == byOld.items[0].key)
        #expect(throws: AIError.self) { _ = try TaxonomyPlanner.parse("不知道", taxonomy: Self.tax) }
        #expect(throws: AIError.self) { _ = try TaxonomyPlanner.parse(#"{"categories":[{"name":"其他","note":"","continues":""}]}"#, taxonomy: Self.tax) }
    }

    @Test func appliesPlan() throws {
        var p = try TaxonomyPlanner.parse(Self.reply, taxonomy: Self.tax)
        let now = Date(timeIntervalSince1970: 1000)
        let cats = TaxonomyPlanner.apply(p, to: Self.tax.categories, now: now, newId: { "cnew001" })
        #expect(cats.map(\.id) == ["ai", "tools", "cnew001", "other", "dev", "old"])
        #expect(cats[0].name == "AI 协作与提示词" && cats[0].note == "怎么用好模型" && cats[0].updatedAt == now)
        #expect(cats[4].retired == true && cats[4].mergedInto == "ai")
        #expect(cats[5].retired == true && cats[5].mergedInto == "other" && cats[5].updatedAt != now)     // 原来就停用的不动
        let t = Taxonomy(categories: cats)
        #expect(t.active.map(\.id) == ["ai", "tools", "cnew001", "other"] && t.resolve("dev") == "ai")

        // 预览里删掉一行：沿用的变成去掉，并入它的改并入「其他」
        p.remove(p.items[0].key)
        #expect(p.items.count == 2 && Set(p.removals.map(\.id)) == ["dev", "ai"] && p.removals.allSatisfy { $0.into == nil })
        let cats2 = TaxonomyPlanner.apply(p, to: Self.tax.categories, now: now, newId: { "cnew001" })
        #expect(Taxonomy(categories: cats2).resolve("dev") == "other" && Taxonomy(categories: cats2).resolve("ai") == "other")

        var bad = p
        bad.items[0].name = " "
        #expect(bad.problem() != nil)
        bad.items[0].name = bad.items[1].name
        #expect(bad.problem()?.contains("都叫") == true)
        bad.items[0].name = "其他"
        #expect(bad.problem() != nil)
    }

    @Test func promptListsArticlesAndCurrentTable() {
        let p = TaxonomyPlanner.build(articles: [], taxonomy: Self.tax)
        #expect(p.system.contains("AI 与大模型（0 篇）") && !p.system.contains("旧分类") && p.system.contains("其他（0 篇）"))
        #expect(p.user.contains("库里共 0 篇"))
        #expect((try? JSONSerialization.jsonObject(with: p.schemaJSON)) != nil)
    }

    @Test func indexAppliesPlanAndKeepsArticlesReachable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sc-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = Paths(root: root.appendingPathComponent("iCloud"), local: root.appendingPathComponent("local"))
        try paths.ensure()
        try TaxonomyStore.save(categories: Self.tax.categories, paths)
        let index = LibraryIndex(paths: paths)
        _ = await index.refresh()
        let p = try TaxonomyPlanner.parse(Self.reply, taxonomy: await index.currentTaxonomy())
        try await index.applyPlan(p)
        let t = TaxonomyStore.load(paths)
        #expect(t.active.map(\.name) == ["AI 协作与提示词", "网络与效率工具", "账号与订阅", "其他"])
        #expect(t.resolve("dev") == "ai" && t.category("ai")?.name == "AI 协作与提示词")
        var bad = p
        bad.items[1].name = ""
        await #expect(throws: LibraryIndex.TaxonomyError.self) { try await index.applyPlan(bad) }
    }
}
