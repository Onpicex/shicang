import Foundation
import Testing
@testable import ShicangCore

/// 微信聊天记录：解析、排序、拼成一篇、机器人收消息到入库（全是假数据，不联网）
@Suite struct ChatRecordTests {
    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: UInt8(7), count: 300))
    static let png = Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: UInt8(9), count: 300))
    static let pdf = Data("%PDF-1.4 fake".utf8)

    /// 电脑版：几条消息的文字合成一段，遇到图片断开
    static let desktop1 = """
    甲同学
    2026年12月04日  8:23
    这个工具正式发布了

    乙同学
    2026年12月04日  8:24
    做啥用的这个？
    第二行

    甲同学
    2026年12月04日  8:25
    [图片] 微信图片_20261204082514_1.dat
    """

    @Test func parseDesktopText() throws {
        let es = try #require(ChatRecord.parse(Self.desktop1))
        #expect(es.count == 3)
        #expect(es.map(\.speaker) == ["甲同学", "乙同学", "甲同学"])
        #expect(es[0].parts == [.text("这个工具正式发布了")])
        #expect(es[1].parts == [.text("做啥用的这个？\n第二行")])
        #expect(es[2].parts == [.image(name: "微信图片_20261204082514_1.dat")])
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: try #require(es[1].time))
        #expect(c.year == 2026 && c.month == 12 && c.day == 4 && c.hour == 8 && c.minute == 24)
    }

    @Test func parsePlaceholders() {
        #expect(ChatRecord.part("[文件] 报告 v2.pdf") == .file(name: "报告 v2.pdf"))
        #expect(ChatRecord.part("[图片]") == .image(name: ""))
        #expect(ChatRecord.part("[链接] 一篇文章的标题... https://mp.weixin.qq.com/s?__biz=AAA&mid=1&idx=1&sn=abc")
                == .link(title: "一篇文章的标题...", url: "https://mp.weixin.qq.com/s?__biz=AAA&mid=1&idx=1&sn=abc"))
        // 网址参数里又带一个网址：整段都是地址
        #expect(ChatRecord.part("[链接] 标题 https://example.com/go?to=https://example.org/x")
                == .link(title: "标题", url: "https://example.com/go?to=https://example.org/x"))
        // 正文里提到 [图片] 两个字、多行内容：都是普通文字
        #expect(ChatRecord.part("[图片] 这张\n很好看") == .text("[图片] 这张\n很好看"))
        #expect(ChatRecord.part("[视频] a.mp4") == .text("[视频] a.mp4"))
    }

    @Test func notAChatRecord() {
        #expect(ChatRecord.parse("https://example.com/post/1") == nil)
        #expect(ChatRecord.parse("随手记一句话\n第二行") == nil)
        #expect(ChatRecord.parse("会议安排\n2026年12月04日  8:23") == nil || ChatRecord.parse("会议安排\n2026年12月04日  8:23")?.count == 1)
        // 开头有别的文字的不算
        #expect(ChatRecord.parse("前言\n\n甲\n2026年12月04日  8:23\n你好") == nil)
        // 内容里出现日期样子的一行，但前面不是「空行＋名字」：不拆
        let es = ChatRecord.parse("甲\n2026年12月04日  8:23\n约个时间\n2026年12月05日  9:00\n行吗")
        #expect(es?.count == 1)
    }

    @Test func orderKeys() {
        #expect(ChatRecord.orderKey(clientId: "mmassistant_bypmsg_inbox_abc@im.wechat_1700000159_37_xwechat_204") == [0, 204])
        #expect(ChatRecord.orderKey(clientId: "mmassistant_bypmsg_inbox_abc@im.wechat_21_1700000536") == [1700000536, 21])
        #expect(ChatRecord.orderKey(clientId: "something-else") == nil)
        struct M { var cid: String; var t: Int; var n: String }
        // 到达顺序和服务器时间都是乱的，编号是对的
        let desk = [M(cid: "x_1_xwechat_204", t: 10, n: "b"), M(cid: "x_1_xwechat_202", t: 30, n: "a"), M(cid: "x_1_xwechat_211", t: 20, n: "c")]
        #expect(ChatRecord.sorted(desk, clientId: \.cid, time: \.t).map(\.n) == ["a", "b", "c"])
        let phone = [M(cid: "x_26_1700000536", t: 1, n: "c"), M(cid: "x_9_1700000536", t: 2, n: "a"), M(cid: "x_21_1700000536", t: 3, n: "b")]
        #expect(ChatRecord.sorted(phone, clientId: \.cid, time: \.t).map(\.n) == ["a", "b", "c"])
        // 有一条没编号：退回按时间
        let mixed = [M(cid: "x_1_xwechat_204", t: 30, n: "b"), M(cid: "", t: 10, n: "a")]
        #expect(ChatRecord.sorted(mixed, clientId: \.cid, time: \.t).map(\.n) == ["a", "b"])
    }

    @Test func buildDesktopBatch() throws {
        // 电脑版实测的样子：文字段先到好几段，图片晚到，按顺序填回占位
        let text2 = "乙同学\n2026年12月04日  8:26\n对比一下\n\n乙同学\n2026年12月04日  8:26\n[图片] 微信图片_2.dat"
        let built = try #require(ChatRecord.build([
            .init(id: "1", body: .text(Self.desktop1)),
            .init(id: "2", body: .text(text2)),
            .init(id: "3", body: .image(Self.jpeg)),
            .init(id: "4", body: .image(Self.png)),
        ], capturedAt: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(built.messages == 5 && built.images == 2 && built.files == 0 && built.missing == 0)
        let a = built.extraction.article
        #expect(a.source == .clip && a.extractor == "wechat-chat@1")
        #expect(a.title == "这个工具正式发布了")
        #expect(a.author == "甲同学、乙同学")
        #expect(a.stats.images == 2 && a.stats.imagesSaved == 2)
        // 每条消息：一行「谁 时间」，然后内容；图片在原位置
        let kinds = a.blocks.map { $0.role == "speaker" ? "who" : $0.type.rawValue }
        #expect(kinds == ["who", "paragraph", "who", "paragraph", "who", "image", "who", "paragraph", "who", "image"])
        #expect(a.blocks[0].inlines?.first?.text == "甲同学" && a.blocks[0].inlines?.first?.bold == true)
        #expect(a.blocks[0].inlines?.last?.text == "  08:23")            // 同一天只写时分
        #expect(a.blocks[5].image?.file == "images/c01.jpg" && a.blocks[9].image?.file == "images/c02.png")
        #expect(built.extraction.attachments.map(\.path) == ["images/c01.jpg", "images/c02.png"])
        #expect(built.extraction.attachments[0].data == Self.jpeg)
        // 同一批消息再来一次：去重键相同
        let again = try #require(ChatRecord.build([.init(id: "1", body: .text(Self.desktop1)), .init(id: "2", body: .text(text2)),
                                                   .init(id: "3", body: .image(Self.jpeg)), .init(id: "4", body: .image(Self.png))], capturedAt: Date()))
        #expect(again.extraction.article.id == a.id)
    }

    @Test func buildPhoneBatch() throws {
        // 手机版：一条消息一段；文件按名字对占位；链接卡片成可点的卡片；文字里的网址可点
        let built = try #require(ChatRecord.build([
            .init(id: "a", body: .text("甲同学\n2026年12月03日  00:14\n[图片] mmexport1.jpg")),
            .init(id: "b", body: .image(Self.jpeg)),
            .init(id: "c", body: .text("甲同学\n2026年12月04日  08:13\n看这个 https://example.com/a?x=1 不错")),
            .init(id: "d", body: .text("乙同学\n2026年12月04日  08:13\n[链接] 标题一二三... https://mp.weixin.qq.com/s?__biz=AAA&mid=1&idx=1&sn=abc")),
            .init(id: "e", body: .text("乙同学\n2026年12月04日  11:12\n[文件] 第一份.pdf")),
            .init(id: "f", body: .text("乙同学\n2026年12月04日  11:12\n[文件] 第二份/改.pdf")),
            .init(id: "g", body: .file(name: "第二份/改.pdf", data: Self.pdf)),
            .init(id: "h", body: .file(name: "第一份.pdf", data: nil)),
            .init(id: "i", body: .other),
        ], capturedAt: Date()))
        #expect(built.messages == 5 && built.images == 1 && built.files == 1 && built.missing == 1)
        let a = built.extraction.article
        #expect(a.title == "看这个 不错")
        #expect(a.blocks[0].inlines?.last?.text == "  12-03 00:14")      // 跨天写月日
        let link = try #require(a.blocks.first { $0.inlines?.contains { $0.link != nil } == true })
        #expect(link.inlines?.map(\.text) == ["看这个 ", "https://example.com/a?x=1", " 不错"])
        #expect(link.inlines?[1].link == "https://example.com/a?x=1")
        let card = try #require(a.blocks.first { $0.type == .embed }?.embed)
        #expect(card.title == "标题一二三..." && card.url.hasPrefix("https://mp.weixin.qq.com/s?__biz=AAA") && card.text == "mp.weixin.qq.com")
        let files = a.blocks.filter { $0.file != nil }
        #expect(files.count == 1 && files[0].file?.name == "第二份/改.pdf" && files[0].file?.file == "files/01-第二份_改.pdf")
        #expect(files[0].type == .paragraph && files[0].plainText.hasPrefix("📎 第二份/改.pdf"))      // 老版本当普通段落显示
        #expect(a.blocks.contains { $0.plainText == "[文件没取到] 第一份.pdf" })
        #expect(built.extraction.attachments.map(\.path) == ["images/c01.jpg", "files/01-第二份_改.pdf"])
    }

    @Test func buildLooseMessages() throws {
        // 没有聊天记录格式：直接发的几张图、图片比占位多
        let imgs = try #require(ChatRecord.build([.init(id: "1", body: .image(Self.jpeg)), .init(id: "2", body: .image(Self.png))], capturedAt: Date()))
        #expect(imgs.extraction.article.title == "微信图片" && imgs.images == 2 && imgs.extraction.article.author == nil)
        #expect(ChatRecord.build([.init(id: "1", body: .other)], capturedAt: Date()) == nil)
        #expect(ChatRecord.build([.init(id: "1", body: .text("  "))], capturedAt: Date()) == nil)
        // 占位在、图片没来
        let lost = try #require(ChatRecord.build([.init(id: "1", body: .text(Self.desktop1))], capturedAt: Date()))
        #expect(lost.missing == 1 && lost.images == 0)
        #expect(lost.extraction.article.blocks.last?.plainText == "[图片没取到] 微信图片_20261204082514_1.dat")
        #expect(lost.extraction.article.stats.images == 0)          // 不留一个永远补不到的图片块
    }

    @Test func titles() {
        func t(_ parts: ChatRecord.Part...) -> String { ChatRecord.title([.init(speaker: "甲", time: nil, parts: parts)]) }
        #expect(t(.text("https://example.com/a"), .text("第二条才是话")) == "第二条才是话")
        #expect(t(.text("https://example.com/a"), .link(title: "文章标题", url: "https://example.com")) == "文章标题")
        #expect(t(.image(name: "x.jpg")) == "微信聊天记录")
        #expect(t(.file(name: "报告.pdf")) == "报告.pdf")
        #expect(t(.text(String(repeating: "长", count: 60))).count == 39)
    }

    @Test func safeNames() {
        #expect(ChatRecord.safeFileName("a/b\\c:d.pdf") == "a_b_c_d.pdf")
        #expect(ChatRecord.safeFileName("..hidden") == "hidden")
        #expect(ChatRecord.safeFileName("") == "file")
        let long = ChatRecord.safeFileName(String(repeating: "长", count: 200) + ".pdf")
        #expect(long.count == 74 && long.hasSuffix(".pdf"))
        #expect(ChatRecord.sizeLabel(1_325_624) == "1.3 MB" && ChatRecord.sizeLabel(2048) == "2 KB")
    }

    @Test func rendering() throws {
        let built = try #require(ChatRecord.build([
            .init(id: "a", body: .text("甲同学\n2026年12月04日  08:13\n<b>你好</b>")),
            .init(id: "b", body: .text("甲同学\n2026年12月04日  08:14\n[文件] 说明 (1).pdf")),
            .init(id: "c", body: .file(name: "说明 (1).pdf", data: Self.pdf)),
        ], capturedAt: Date()))
        let html = ReaderHTML.render(built.extraction.article)
        #expect(html.contains("<p class=\"who\"><strong>甲同学</strong><span class=\"when\">  08:13</span></p>"))
        #expect(html.contains("&lt;b&gt;你好&lt;/b&gt;"))
        #expect(html.contains("class=\"embed file\" href=\"shicang-file:files%2F01%2D"))
        #expect(html.contains("PDF · 13 B · 点击打开"))
        #expect(html.contains("微信聊天记录 · 甲同学"))
        let md = Markdown.render(built.extraction.article)
        #expect(md.contains("**甲同学**"))
        #expect(md.contains("](files/01-%E8%AF%B4%E6%98%8E%20%281%29.pdf)"))
    }

    // MARK: 机器人接口

    @Test func parseBotMessages() throws {
        let key = Data((0..<16).map { UInt8($0) })
        let hex = key.map { String(format: "%02x", $0) }.joined()
        let json = """
        {"msgs":[
         {"seq":1,"message_id":7400000000000000001,"from_user_id":"u@im.wechat","client_id":"x_21_1700000536","create_time_ms":1700000536000,"message_type":1,"context_token":"ctx",
          "item_list":[{"type":1,"msg_id":"m1","text_item":{"text":"你好"}}]},
         {"seq":2,"message_id":7400000000000000002,"from_user_id":"u@im.wechat","client_id":"x_22_1700000536","create_time_ms":1700000537000,"message_type":1,
          "item_list":[{"type":2,"image_item":{"aeskey":"\(hex)","media":{"encrypt_query_param":"q1","aes_key":"ignored","full_url":"https://novac2c.cdn.weixin.qq.com/c2c/download?x=1"}}}]},
         {"seq":3,"message_id":7400000000000000003,"from_user_id":"u@im.wechat","client_id":"x_23_1700000536","create_time_ms":1700000538000,"message_type":1,
          "item_list":[{"type":4,"file_item":{"file_name":"a.pdf","len":"13","media":{"encrypt_query_param":"q2","aes_key":"\(Data(hex.utf8).base64EncodedString())"}}}]},
         {"seq":4,"message_id":7400000000000000004,"from_user_id":"bot","message_type":2,"item_list":[{"type":5,"video_item":{}}]}
        ]}
        """
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let ms = (obj["msgs"] as! [[String: Any]]).flatMap(BotMessage.parse)
        #expect(ms.map(\.kind) == [.text, .image, .file, .other])
        #expect(ms[0].id == "7400000000000000001#0" && ms[0].text == "你好" && ms[0].contextToken == "ctx" && ms[0].fromUser)
        #expect(ms[1].media?.key == key && ms[1].media?.url == "https://novac2c.cdn.weixin.qq.com/c2c/download?x=1")   // 图片优先用十六进制那把
        #expect(ms[2].fileName == "a.pdf" && ms[2].media?.key == key && ms[2].media?.query == "q2")                       // 文件的密钥是 base64(十六进制)
        #expect(!ms[3].fromUser)
        // 存盘再读回来不变
        let back = try Coders.decoder.decode([BotMessage].self, from: try Coders.encoder.encode(ms))
        #expect(back == ms)
    }

    @Test func aesRoundTrip() throws {
        let key = Data((0..<16).map { UInt8($0 &* 7) })
        let plain = Data("拾藏 AES-128-ECB 往返测试，长度不是 16 的倍数".utf8)
        let enc = try #require(BotAPI.encrypt(plain, key: key))
        #expect(enc.count % 16 == 0 && enc != plain)
        #expect(BotAPI.decrypt(enc, key: key) == plain)
        #expect(BotAPI.decrypt(enc, key: Data(count: 5)) == nil)
        #expect(BotAPI.aesKey(key.base64EncodedString()) == key)
        #expect(BotAPI.aesKey("not base64!") == nil)
        #expect(BotAPI.hexData("zz") == nil)
    }

    @Test func onlyTencentHosts() {
        #expect(BotAPI.trustedAPI("https://ilinkai.weixin.qq.com") != nil)
        #expect(BotAPI.trustedAPI("http://ilinkai.weixin.qq.com") == nil)             // 不允许 http
        #expect(BotAPI.trustedAPI("https://weixin.qq.com.example.com") == nil)
        #expect(BotAPI.trustedAPI("https://example.com") == nil)
        #expect(BotAPI.trustedMedia("https://novac2c.cdn.weixin.qq.com/c2c/download?x=1") != nil)
        #expect(BotAPI.trustedMedia("https://evil.example.com/qq.com") == nil)
        #expect(BotAPI.trustedMedia("http://novac2c.cdn.weixin.qq.com/x") == nil)
    }

    @Test func loginStatuses() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(BotAPI.loginStatus(from: ["status": "wait"], now: now) == .waiting)
        #expect(BotAPI.loginStatus(from: ["status": "scaned"], now: now) == .scanned)
        #expect(BotAPI.loginStatus(from: ["status": "need_verifycode"], now: now) == .needCode)
        #expect(BotAPI.loginStatus(from: ["status": "expired"], now: now) == .expired)
        #expect(BotAPI.loginStatus(from: ["status": "scaned_but_redirect", "redirect_host": "sh.ilinkai.weixin.qq.com"], now: now) == .redirect("https://sh.ilinkai.weixin.qq.com"))
        #expect(BotAPI.loginStatus(from: ["status": "scaned_but_redirect", "redirect_host": "example.com"], now: now) == .scanned)
        let ok = BotAPI.loginStatus(from: ["status": "confirmed", "bot_token": "t", "ilink_bot_id": "b@im.bot", "ilink_user_id": "u@im.wechat", "baseurl": "https://example.com"], now: now)
        // 服务器给的接口地址不是腾讯域名：不用它
        #expect(ok == .confirmed(BotCredential(token: "t", botId: "b@im.bot", baseURL: BotAPI.defaultBase, userId: "u@im.wechat", connectedAt: now)))
        #expect(BotAPI.loginStatus(from: ["status": "confirmed", "bot_token": "t"], now: now) == .expired)
        #expect(!"\(BotCredential(token: "secret-token", botId: "b", baseURL: "", userId: "u", connectedAt: now))".contains("secret-token"))
    }

    // MARK: 收消息 → 入库

    /// 机器人顶替手机快捷指令：连着发几个链接各抓各的，抓完（或失败）回结果；夹在里面的普通文字照常存
    @Test func receiverHandlesLinks() async throws {
        let (p, base) = try tempPaths()
        defer { try? FileManager.default.removeItem(at: base) }
        let proc = Processor(paths: p, device: DeviceInfo(id: "aaaa", name: "测试 Mac"))
        await proc.setPaused(true)
        try await proc.start()
        let box = Box()
        let rx = ChatReceiver(paths: p, processor: proc, fetch: { _ in nil }, reply: { _, text, ctx in box.add("\(ctx ?? "-")|\(text)") })
        await rx.setQuiet(0.1)
        await rx.setLinkWait(first: 5, total: 10)
        try await rx.connect(BotCredential(token: "t", botId: "b", baseURL: "https://invalid.weixin.qq.com", userId: "u", connectedAt: Date()))
        await rx.feed([
            BotMessage(id: "1", clientId: "x_1_1700000536", contextToken: "c1", kind: .text, text: "https://example.com/post/1"),
            BotMessage(id: "2", clientId: "x_2_1700000536", contextToken: "c2", kind: .text, text: "看看这个 https://example.com/post/2"),
            BotMessage(id: "3", clientId: "x_3_1700000536", contextToken: "c3", kind: .text, text: "顺手记一句：下周一交稿"),
            BotMessage(id: "4", clientId: "x_4_1700000536", contextToken: "c4", kind: .text, text: "小红书的 https://www.xiaohongshu.com/explore/abc"),
        ])
        try await waitFor(box, count: 2)
        // 两个链接进了收件箱（还没抓，所以暂时没回话）；普通文字存成剪藏；不支持的站点当场说明
        #expect(Set(box.all) == ["c4|没存上：暂不支持小红书", "c4|已存到拾藏：「顺手记一句：下周一交稿」"])
        let q = await proc.queue()
        #expect(Set(q.map(\.item.url)) == ["https://example.com/post/1", "https://example.com/post/2"])
        #expect(q.allSatisfy { $0.item.via == "wechat-bot" })
        #expect(await proc.index.all.count == 1)

        // 结局：还在排队 / 失败（带不带自动重试）/ 存好了
        var item = try #require(q.first { $0.item.url.hasSuffix("/1") }?.item)
        guard case .pending = await proc.outcome(of: item) else { Issue.record("应该还在排队"); return }
        item.status = .failed; item.lastError = "HTTP 404"; item.nextRetryAt = nil
        try Inbox(paths: p, device: DeviceInfo(id: "aaaa", name: "测试 Mac")).write(item)
        try await waitFor(box, count: 3)
        #expect(box.all[2] == "c1|没抓到：HTTP 404\n可以在 Mac 上的拾藏里点重试")
        guard case .failed("HTTP 404", willRetry: false) = await proc.outcome(of: item) else { Issue.record("应该是失败"); return }
        // 另一条：文件库里出现了这个键 → 回标题、字数和图片数
        let other = try #require(q.first { $0.item.url.hasSuffix("/2") }?.item)
        var art = ChatRecord.build([.init(id: "z", body: .text("正文一共十个字整整"))], capturedAt: Date())!.extraction.article
        art.id = other.id; art.canonicalId = other.key; art.title = "第二篇的标题"; art.source = .web
        _ = try await LibraryWriter(paths: p).save(Extraction(article: art, rawSnapshots: [], imageReferer: nil))
        await proc.index.add(art)
        try await waitFor(box, count: 4)
        #expect(box.all[3] == "c2|已存好：「第二篇的标题」\n9 字")
        await rx.disconnect()
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var replies: [String] = []
        func add(_ s: String) { lock.withLock { replies.append(s) } }
        var all: [String] { lock.withLock { replies } }
    }

    func waitFor(_ box: Box, count: Int) async throws {
        for _ in 0..<200 where box.all.count < count { try await Task.sleep(nanoseconds: 25_000_000) }
        #expect(box.all.count >= count)
    }

    @Test func receiverSavesBatch() async throws {
        let (p, base) = try tempPaths()
        defer { try? FileManager.default.removeItem(at: base) }
        let proc = Processor(paths: p, device: DeviceInfo(id: "aaaa", name: "测试 Mac"))
        await proc.setPaused(true)
        try await proc.start()
        let box = Box()
        let rx = ChatReceiver(paths: p, processor: proc,
                              fetch: { m in m.url == "img" ? Self.jpeg : m.url == "pdf" ? Self.pdf : nil },
                              reply: { _, text, ctx in box.add("\(ctx ?? "-")|\(text)") })
        await rx.setQuiet(0.15)
        try await rx.connect(BotCredential(token: "t", botId: "b", baseURL: "https://invalid.weixin.qq.com", userId: "u", connectedAt: Date()))
        // 乱序到达：按编号排回去
        await rx.feed([
            BotMessage(id: "3", clientId: "x_23_1700000536", contextToken: "c3", kind: .file, fileName: "说明.pdf", media: .init(url: "pdf")),
            BotMessage(id: "1", clientId: "x_21_1700000536", contextToken: "c1", kind: .text, text: "甲同学\n2026年12月04日  08:13\n[图片] a.jpg"),
        ])
        await rx.feed([
            BotMessage(id: "2", clientId: "x_22_1700000536", contextToken: "c2", kind: .image, media: .init(url: "img")),
            BotMessage(id: "0", clientId: "x_20_1700000536", contextToken: "c0", kind: .text, text: "甲同学\n2026年12月04日  08:12\n开会纪要"),
            BotMessage(id: "2", clientId: "x_22_1700000536", kind: .image, media: .init(url: "img")),        // 重复的不算
        ])
        try await waitFor(box, count: 1)
        #expect(box.all == ["c3|已存到拾藏：3 条消息、1 张图、1 个文件\n「开会纪要」"])
        let all = await proc.index.all
        #expect(all.count == 1 && all[0].title == "开会纪要" && all[0].imagesSaved == 1)
        let dir = p.folder(for: all[0].id)
        #expect(try Data(contentsOf: dir.appendingPathComponent("images/c01.jpg")) == Self.jpeg)
        #expect(try Data(contentsOf: dir.appendingPathComponent("files/01-说明.pdf")) == Self.pdf)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("article.md").path))
        #expect(!FileManager.default.fileExists(atPath: BotStore.pendingURL(p).path))      // 存完清掉暂存
        // 凭据文件只有本人能读
        let mode = try FileManager.default.attributesOfItem(atPath: BotStore.url(p).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // 单独一段普通文字：当剪藏；单独一个链接：进收件箱抓原文
        await rx.feed([BotMessage(id: "9", contextToken: "c9", kind: .text, text: "随手记：周五之前把报告改完")])
        try await waitFor(box, count: 2)
        #expect(box.all[1].hasPrefix("c9|已存到拾藏：「随手记"))
        // 处理器停着：链接进了收件箱但没人抓 → 过一会儿先回一句「还在抓」
        await rx.setLinkWait(first: 0.1, total: 0.3)
        await rx.feed([BotMessage(id: "10", contextToken: "c10", kind: .text, text: "https://example.com/post/1")])
        try await waitFor(box, count: 3)
        #expect(box.all[2] == "c10|已收到链接，还在抓原文，存好再告诉你")
        #expect(await proc.queue().count == 1)
        // 只有视频：说明存不了
        await rx.feed([BotMessage(id: "11", contextToken: "c11", kind: .other)])
        try await waitFor(box, count: 4)
        #expect(box.all[3].hasPrefix("c11|没存上"))

        await rx.disconnect()
        #expect(!FileManager.default.fileExists(atPath: BotStore.url(p).path))
        #expect(await rx.currentStatus().state == .off)
    }
}
