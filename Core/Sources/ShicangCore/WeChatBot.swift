import Foundation
import CommonCrypto

// MARK: 微信机器人（腾讯官方 ilink 通道）：扫码连接后，在微信里发给机器人的内容由这台 Mac 取回来存进文件库
//
// 只连腾讯的两个地址（都是 https）：接口 ilinkai.weixin.qq.com、附件 novac2c.cdn.weixin.qq.com。
// 凭据只存本机 Application Support/拾藏/wechat-bot.json（600），不进 iCloud：哪台 Mac 扫的码，就由哪台收。

public struct BotCredential: Codable, Sendable, Equatable {
    public var token: String
    public var botId: String
    public var baseURL: String
    public var userId: String          // 扫码的那个微信：只收它发来的
    public var connectedAt: Date
    public init(token: String, botId: String, baseURL: String, userId: String, connectedAt: Date) {
        self.token = token; self.botId = botId; self.baseURL = baseURL; self.userId = userId; self.connectedAt = connectedAt
    }
}

extension BotCredential: CustomStringConvertible, CustomDebugStringConvertible {
    /// 打日志时不带凭据
    public var description: String { "BotCredential(已连接 \(connectedAt))" }
    public var debugDescription: String { description }
}

public enum BotStore {
    public static func url(_ paths: Paths) -> URL { paths.local.appendingPathComponent("wechat-bot.json") }
    static func cursorURL(_ paths: Paths) -> URL { paths.local.appendingPathComponent("wechat-bot-cursor.txt") }
    static func pendingURL(_ paths: Paths) -> URL { paths.local.appendingPathComponent("wechat-bot-pending.json") }

    public static func load(_ paths: Paths) -> BotCredential? {
        (try? Data(contentsOf: url(paths))).flatMap { try? Coders.decoder.decode(BotCredential.self, from: $0) }
    }
    public static func save(_ c: BotCredential, _ paths: Paths) throws {
        try PrivateFile.write(try Coders.encoder.encode(c), to: url(paths))
    }
    public static func clear(_ paths: Paths) {
        for u in [url(paths), cursorURL(paths), pendingURL(paths)] { try? FileManager.default.removeItem(at: u) }
    }
}

/// 机器人收到的一条内容（一条微信消息里的一个条目）
public struct BotMessage: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case text, image, file, other }
    public struct Media: Codable, Sendable, Equatable {
        public var url: String?        // 服务器给的完整下载地址
        public var query: String?      // 没给完整地址时用它拼
        public var key: Data?          // AES-128 密钥（16 字节）；没有＝不加密
        public init(url: String? = nil, query: String? = nil, key: Data? = nil) { self.url = url; self.query = query; self.key = key }
    }
    public var id: String
    public var clientId: String
    public var createMs: Int
    public var from: String
    public var fromUser: Bool
    public var contextToken: String?
    public var kind: Kind
    public var text: String?
    public var fileName: String?
    public var media: Media?

    public init(id: String, clientId: String = "", createMs: Int = 0, from: String = "", fromUser: Bool = true, contextToken: String? = nil,
                kind: Kind, text: String? = nil, fileName: String? = nil, media: Media? = nil) {
        self.id = id; self.clientId = clientId; self.createMs = createMs; self.from = from; self.fromUser = fromUser
        self.contextToken = contextToken; self.kind = kind; self.text = text; self.fileName = fileName; self.media = media
    }

    /// 接口返回的一条消息 → 每个条目一条
    public static func parse(_ msg: [String: Any]) -> [BotMessage] {
        func str(_ v: Any?) -> String { (v as? String) ?? (v as? NSNumber)?.stringValue ?? "" }
        let mid = str(msg["message_id"])
        let items = msg["item_list"] as? [[String: Any]] ?? []
        return items.enumerated().map { i, it in
            var m = BotMessage(id: mid.isEmpty ? str(it["msg_id"]) : "\(mid)#\(i)", clientId: str(msg["client_id"]),
                               createMs: (msg["create_time_ms"] as? NSNumber)?.intValue ?? 0, from: str(msg["from_user_id"]),
                               fromUser: (msg["message_type"] as? NSNumber)?.intValue == 1,
                               contextToken: msg["context_token"] as? String, kind: .other)
            func media(_ d: [String: Any]?, hexKey: String? = nil) -> Media? {
                guard let d else { return nil }
                let url = d["full_url"] as? String, query = d["encrypt_query_param"] as? String
                guard !(url ?? "").isEmpty || !(query ?? "").isEmpty else { return nil }
                return Media(url: url, query: query, key: hexKey.flatMap(BotAPI.hexData) ?? (d["aes_key"] as? String).flatMap(BotAPI.aesKey))
            }
            switch (it["type"] as? NSNumber)?.intValue {
            case 1:
                m.kind = .text
                m.text = (it["text_item"] as? [String: Any])?["text"] as? String
            case 2:
                let img = it["image_item"] as? [String: Any]
                m.kind = .image
                m.media = media(img?["media"] as? [String: Any], hexKey: img?["aeskey"] as? String)
            case 4:
                let f = it["file_item"] as? [String: Any]
                m.kind = .file
                m.fileName = f?["file_name"] as? String
                m.media = media(f?["media"] as? [String: Any])
            default:
                break
            }
            return m
        }
    }
}

public enum BotLoginStatus: Sendable, Equatable {
    case waiting, scanned, needCode, expired, blocked, alreadyBound
    case redirect(String)               // 换一个接口地址继续问
    case confirmed(BotCredential)
}

public struct BotUpdates: Sendable {
    public var errcode: Int
    public var errmsg: String
    public var cursor: String?
    public var messages: [BotMessage]
}

public enum BotAPI {
    public static let defaultBase = "https://ilinkai.weixin.qq.com"
    static let cdnBase = "https://novac2c.cdn.weixin.qq.com/c2c"
    /// 协议版本跟随腾讯官方插件 @tencent-weixin/openclaw-weixin 2.4.10
    static let channelVersion = "2.4.10"
    static let clientVersion = String((2 << 16) | (4 << 8) | 10)
    static var baseInfo: [String: Any] { ["channel_version": channelVersion, "bot_agent": "Shicang/0.1"] }
    public static let sessionExpired = -14
    static let maxMediaBytes = 100 * 1024 * 1024

    /// 凭据只发给腾讯的接口地址
    static func trustedAPI(_ s: String) -> URL? {
        guard let u = URL(string: s), NetPolicy.allowed(u), let h = u.host?.lowercased(), h.hasSuffix(".weixin.qq.com") else { return nil }
        return u
    }
    /// 附件只从腾讯的域名下载
    static func trustedMedia(_ s: String) -> URL? {
        guard let u = URL(string: s), NetPolicy.allowed(u), let h = u.host?.lowercased(), h.hasSuffix(".qq.com") else { return nil }
        return u
    }

    static func call(base: String, endpoint: String, body: [String: Any]?, token: String?, timeout: Double) async throws -> [String: Any] {
        guard let b = trustedAPI(base), let url = URL(string: endpoint, relativeTo: b.absoluteString.hasSuffix("/") ? b : URL(string: b.absoluteString + "/")) else {
            throw ExtractError.unsupported("微信接口地址不对")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue("bot", forHTTPHeaderField: "iLink-App-Id")
        req.setValue(clientVersion, forHTTPHeaderField: "iLink-App-ClientVersion")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("ilink_bot_token", forHTTPHeaderField: "AuthorizationType")
            req.setValue(Data(String(UInt32.random(in: 0...UInt32.max)).utf8).base64EncodedString(), forHTTPHeaderField: "X-WECHAT-UIN")
            if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        }
        let (data, resp) = try await HTTP.session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw ExtractError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, "微信接口 \(endpoint.split(separator: "?").first ?? "")")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ExtractError.parse("微信接口返回的不是 JSON") }
        return obj
    }

    // MARK: 扫码连接

    /// 要一个新的二维码：qrcode 用来查扫码结果，url 是二维码的内容（画成二维码给手机微信扫）
    public static func loginQR() async throws -> (qrcode: String, url: String) {
        let r = try await call(base: defaultBase, endpoint: "ilink/bot/get_bot_qrcode?bot_type=3", body: ["local_token_list": [String]()], token: nil, timeout: 20)
        guard let q = r["qrcode"] as? String, let u = r["qrcode_img_content"] as? String, !q.isEmpty, !u.isEmpty else {
            throw ExtractError.parse("没拿到二维码")
        }
        return (q, u)
    }

    /// 查一次扫码结果（服务器会挂住请求最多半分钟）。code＝手机上显示的配对数字（要求时才带）
    public static func loginStatus(qrcode: String, base: String = defaultBase, code: String? = nil, now: Date = Date()) async throws -> BotLoginStatus {
        var ep = "ilink/bot/get_qrcode_status?qrcode=\(qrcode.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
        if let code, !code.isEmpty { ep += "&verify_code=\(code.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }
        let r: [String: Any]
        do { r = try await call(base: base, endpoint: ep, body: nil, token: nil, timeout: 38) } catch let e as URLError where e.code == .timedOut { return .waiting }
        return loginStatus(from: r, now: now)
    }

    static func loginStatus(from r: [String: Any], now: Date) -> BotLoginStatus {
        switch r["status"] as? String {
        case "scaned": return .scanned
        case "need_verifycode": return .needCode
        case "expired": return .expired
        case "verify_code_blocked": return .blocked
        case "binded_redirect": return .alreadyBound
        case "scaned_but_redirect":
            if let h = r["redirect_host"] as? String, trustedAPI("https://\(h)") != nil { return .redirect("https://\(h)") }
            return .scanned
        case "confirmed":
            guard let t = r["bot_token"] as? String, let id = r["ilink_bot_id"] as? String, let uid = r["ilink_user_id"] as? String,
                  !t.isEmpty, !id.isEmpty, !uid.isEmpty else { return .expired }
            let base = (r["baseurl"] as? String).flatMap { trustedAPI($0) != nil ? $0 : nil } ?? defaultBase
            return .confirmed(BotCredential(token: t, botId: id, baseURL: base, userId: uid, connectedAt: now))
        default: return .waiting
        }
    }

    // MARK: 收发

    /// 取新消息（服务器挂住请求直到有消息或半分钟）。超时算「没有新消息」
    public static func getUpdates(_ c: BotCredential, cursor: String) async throws -> BotUpdates {
        let r: [String: Any]
        do {
            r = try await call(base: c.baseURL, endpoint: "ilink/bot/getupdates", body: ["get_updates_buf": cursor, "base_info": baseInfo], token: c.token, timeout: 45)
        } catch let e as URLError where e.code == .timedOut {
            return BotUpdates(errcode: 0, errmsg: "", cursor: nil, messages: [])
        }
        let ret = (r["ret"] as? NSNumber)?.intValue ?? 0, err = (r["errcode"] as? NSNumber)?.intValue ?? 0
        let msgs = (r["msgs"] as? [[String: Any]] ?? []).flatMap(BotMessage.parse)
        return BotUpdates(errcode: err != 0 ? err : ret, errmsg: r["errmsg"] as? String ?? "", cursor: r["get_updates_buf"] as? String, messages: msgs)
    }

    /// 机器人回一句话（context＝对方最近一条消息带的上下文，没有它发不出去）
    public static func send(_ c: BotCredential, text: String, context: String?) async throws {
        let msg: [String: Any] = ["to_user_id": c.userId, "client_id": UUID().uuidString, "message_type": 2, "message_state": 2,
                                  "context_token": context ?? "", "item_list": [["type": 1, "text_item": ["text": text]]]]
        let r = try await call(base: c.baseURL, endpoint: "ilink/bot/sendmessage", body: ["msg": msg, "base_info": baseInfo], token: c.token, timeout: 15)
        if let ret = (r["ret"] as? NSNumber)?.intValue, ret != 0 { throw ExtractError.parse("回执没发出去（\(ret)）") }
    }

    /// 下载一个附件并解密；取不到返回 nil
    public static func fetch(_ m: BotMessage.Media) async -> Data? {
        let s = (m.url?.isEmpty == false ? m.url : nil)
            ?? m.query.map { "\(cdnBase)/download?encrypted_query_param=\($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }
        guard let s, let url = trustedMedia(s) else { return nil }
        guard let (data, resp) = try? await HTTP.get(url, ua: UA.app, retries: 1), resp.statusCode == 200, !data.isEmpty, data.count <= maxMediaBytes else { return nil }
        guard let key = m.key else { return data }
        return decrypt(data, key: key)
    }

    // MARK: 密钥与解密（AES-128-ECB，PKCS7）

    static func hexData(_ s: String) -> Data? {
        let c = Array(s.utf8)
        guard c.count % 2 == 0, !c.isEmpty else { return nil }
        var out = Data(capacity: c.count / 2)
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(decoding: c[i...i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    /// 接口里的密钥有两种写法：base64(16 字节)，或 base64(32 个十六进制字符)
    static func aesKey(_ base64: String) -> Data? {
        guard let d = Data(base64Encoded: base64) else { return nil }
        if d.count == 16 { return d }
        if d.count == 32, let hex = String(data: d, encoding: .ascii), let k = hexData(hex), k.count == 16 { return k }
        return nil
    }

    static func crypt(_ data: Data, key: Data, op: CCOperation) -> Data? {
        guard key.count == kCCKeySizeAES128 else { return nil }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var n = 0
        let cap = out.count
        let st = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            k.baseAddress, key.count, nil, i.baseAddress, data.count, o.baseAddress, cap, &n)
                }
            }
        }
        guard st == kCCSuccess else { return nil }
        out.count = n
        return out
    }
    static func decrypt(_ data: Data, key: Data) -> Data? { crypt(data, key: key, op: CCOperation(kCCDecrypt)) }
    static func encrypt(_ data: Data, key: Data) -> Data? { crypt(data, key: key, op: CCOperation(kCCEncrypt)) }
}

// MARK: 接收

public struct BotStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case off                    // 没连接
        case running                // 在收
        case expired                // 登录过期，要重新扫码
        case failing(String)        // 连不上，会自己重试
    }
    public var state: State = .off
    public var connectedAt: Date?
    public var lastSavedAt: Date?
    public var lastNote: String?    // 最近一次收到后的结果（和回给微信的话一样）
    public init() {}
}

/// 一直向腾讯要新消息；几秒内连续到的算一批，拼成一条存进文件库，再在微信里回一句结果
public actor ChatReceiver {
    public typealias Fetch = @Sendable (BotMessage.Media) async -> Data?
    public typealias Reply = @Sendable (BotCredential, String, String?) async -> Void

    let paths: Paths
    let processor: Processor
    let fetch: Fetch
    let reply: Reply
    /// 最后一条到了之后再等多久算一批结束（电脑版发图有间隔；测试里调小）
    public private(set) var quiet: Double = 8
    public func setQuiet(_ v: Double) { quiet = v }

    private var cred: BotCredential?
    private var cursor = ""
    private var pending: [BotMessage] = []        // 还没凑成一批的
    private var inFlight: [BotMessage] = []       // 正在存的这一批
    private var generation = 0
    private var flushToken = 0
    private var flushing = false
    private var status = BotStatus()
    private var handler: (@Sendable (BotStatus) -> Void)?

    public init(paths: Paths, processor: Processor, fetch: Fetch? = nil, reply: Reply? = nil) {
        self.paths = paths; self.processor = processor
        self.fetch = fetch ?? { await BotAPI.fetch($0) }
        self.reply = reply ?? { c, text, ctx in try? await BotAPI.send(c, text: text, context: ctx) }
    }

    public func setHandler(_ h: @escaping @Sendable (BotStatus) -> Void) { handler = h; h(status) }
    public func currentStatus() -> BotStatus { status }
    public var isConnected: Bool { cred != nil }
    private func emit() { handler?(status) }

    /// App 启动时调：本机有凭据就开始收；上次没存完的一批接着存
    public func start() {
        guard cred == nil, let c = BotStore.load(paths) else { return }
        cred = c
        cursor = (try? String(contentsOf: BotStore.cursorURL(paths), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let d = try? Data(contentsOf: BotStore.pendingURL(paths)), let p = try? Coders.decoder.decode([BotMessage].self, from: d), !p.isEmpty {
            pending = p
            scheduleFlush()
        }
        begin(c)
    }

    /// 扫码成功：存凭据，从头开始收
    public func connect(_ c: BotCredential) throws {
        generation += 1
        BotStore.clear(paths)
        try BotStore.save(c, paths)
        cred = c; cursor = ""; pending = []; inFlight = []
        begin(c)
    }

    public func disconnect() {
        generation += 1
        BotStore.clear(paths)
        cred = nil; cursor = ""; pending = []; inFlight = []
        status = BotStatus()
        emit()
    }

    private func begin(_ c: BotCredential) {
        generation += 1
        status = BotStatus()
        status.state = .running
        status.connectedAt = c.connectedAt
        emit()
        let gen = generation
        Task { await self.run(gen) }
    }

    private func run(_ gen: Int) async {
        var fails = 0
        while gen == generation, let c = cred {
            do {
                let r = try await BotAPI.getUpdates(c, cursor: cursor)
                guard gen == generation else { return }
                if r.errcode == BotAPI.sessionExpired {
                    status.state = .expired
                    emit()
                    return
                }
                if r.errcode != 0 { throw ExtractError.parse("微信接口报错 \(r.errcode) \(r.errmsg)") }
                fails = 0
                if status.state != .running { status.state = .running; emit() }
                feed(r.messages.filter { $0.fromUser && $0.from == c.userId })       // 先落盘再推进位置：中途退出不丢
                if let cur = r.cursor, !cur.isEmpty, cur != cursor {
                    cursor = cur
                    try? PrivateFile.write(Data(cur.utf8), to: BotStore.cursorURL(paths))
                }
            } catch {
                guard gen == generation else { return }
                fails += 1
                if fails >= 3 {
                    let s = BotStatus.State.failing(Extractors.classify(error).message)
                    if status.state != s { status.state = s; emit() }
                }
                try? await Task.sleep(nanoseconds: UInt64(min(60, 3 * fails)) * 1_000_000_000)
            }
        }
    }

    /// 收到消息（测试和调试指令也从这里灌）
    public func feed(_ msgs: [BotMessage]) {
        var known = Set((pending + inFlight).map(\.id))
        let fresh = msgs.filter { known.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        pending += fresh
        persistPending()
        scheduleFlush()
    }

    private func persistPending() {
        let all = inFlight + pending
        if all.isEmpty { try? FileManager.default.removeItem(at: BotStore.pendingURL(paths)); return }
        if let d = try? Coders.encoder.encode(all) { try? PrivateFile.write(d, to: BotStore.pendingURL(paths)) }
    }

    private func scheduleFlush() {
        flushToken += 1
        let token = flushToken, wait = quiet
        Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, wait) * 1_000_000_000))
            await self.flush(token)
        }
    }

    private func flush(_ token: Int) async {
        guard token == flushToken, !flushing, !pending.isEmpty else { return }
        flushing = true
        let gen = generation
        let batch = ChatRecord.sorted(pending, clientId: \.clientId, time: \.createMs)
        inFlight = batch
        pending = []
        let note = await save(batch)
        flushing = false
        guard gen == generation else { return }
        inFlight = []
        persistPending()
        if let note { await report(note, batch.compactMap(\.contextToken).last) }
        if !pending.isEmpty { scheduleFlush() }          // 存的时候又来了新的
    }

    /// 记下结果，并在微信里回一句
    private func report(_ note: String, _ context: String?) async {
        status.lastSavedAt = Date()
        status.lastNote = note
        emit()
        if let c = cred { await reply(c, note, context) }
    }

    /// 单独发来的一条文字（不是聊天记录格式）里有链接：当作「收藏这个链接」，和手机快捷指令一样
    static func isLink(_ m: BotMessage) -> Bool {
        guard m.kind == .text, let t = m.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return false }
        return ChatRecord.parse(t) == nil && Clip.looksLikeLink(t)
    }

    /// 一批消息 → 存进文件库；返回回给微信的那句话（只有链接时没有：每个链接抓完各回各的）
    private func save(_ batch: [BotMessage]) async -> String? {
        // 链接一个一个抓原文（连着发几个也是各存各的），其余的才算一段内容
        for m in batch where Self.isLink(m) { await saveLink(m) }
        let batch = batch.filter { !Self.isLink($0) }
        guard !batch.isEmpty else { return nil }
        // 单独一段普通文字：存成剪藏
        if batch.count == 1, batch[0].kind == .text, let t = batch[0].text?.trimmingCharacters(in: .whitespacesAndNewlines), ChatRecord.parse(t) == nil {
            guard t.count >= 2 else { return "没存上：内容太短" }
            return Self.note(await processor.saveClip(ClipInput(text: t), via: "wechat-bot"), detail: "")
        }
        let fetch = self.fetch
        let incoming = await withTaskGroup(of: (Int, ChatRecord.Incoming).self) { g -> [ChatRecord.Incoming] in
            for (i, m) in batch.enumerated() {
                g.addTask {
                    switch m.kind {
                    case .text: return (i, .init(id: m.id, body: .text(m.text ?? "")))
                    case .image: return (i, .init(id: m.id, body: .image(m.media == nil ? nil : await fetch(m.media!))))
                    case .file: return (i, .init(id: m.id, body: .file(name: m.fileName ?? "文件", data: m.media == nil ? nil : await fetch(m.media!))))
                    case .other: return (i, .init(id: m.id, body: .other))
                    }
                }
            }
            var out: [(Int, ChatRecord.Incoming)] = []
            for await x in g { out.append(x) }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        guard let built = ChatRecord.build(incoming, capturedAt: Date()) else { return "没存上：这类消息（视频、语音等）暂时存不了" }
        var parts = ["\(built.messages) 条消息"]
        if built.images > 0 { parts.append("\(built.images) 张图") }
        if built.files > 0 { parts.append("\(built.files) 个文件") }
        var detail = parts.joined(separator: "、")
        if built.missing > 0 { detail += "（有 \(built.missing) 个图片或文件没取到）" }
        return Self.note(await processor.saveChat(built.extraction), detail: detail)
    }

    // MARK: 链接：进收件箱抓原文，抓完再回结果

    /// 多久没抓完先回一句「还在抓」、最多等多久（测试里调小）
    public private(set) var linkWait: (first: Double, total: Double) = (30, 150)
    public func setLinkWait(first: Double, total: Double) { linkWait = (first, total) }

    private func saveLink(_ m: BotMessage) async {
        let text = m.text ?? ""
        switch await processor.enqueue(text, via: "wechat-bot") {
        case .queued(let item), .alreadyQueued(let item):
            let gen = generation, ctx = m.contextToken
            Task { await self.watch(item, ctx, gen) }
        case .exists(_, let title): await report("这篇已经存过了：「\(title)」", m.contextToken)
        case .highlightAdded(_, let title): await report("这篇已经存过了，这次带的文字记进了「我的摘录」：「\(title)」", m.contextToken)
        case .clipped(_, let title): await report("已存到拾藏：「\(title)」", m.contextToken)
        case .rejected(let why): await report("没存上：\(why)", m.contextToken)
        }
    }

    /// 等这个链接抓完，回标题和图片数；失败回原因
    private func watch(_ item: InboxItem, _ context: String?, _ gen: Int) async {
        let start = Date()
        var told = false
        while gen == generation {
            switch await processor.outcome(of: item) {
            case .saved(let s):
                var line = "已存好"
                if let s {
                    line += "：「\(s.title)」\n\(s.chars) 字"
                    if s.images > 0 { line += s.imagesSaved == s.images ? "、\(s.images) 张图" : "、图 \(s.imagesSaved)/\(s.images)（缺的稍后自动补）" }
                }
                await report(line, context)
                return
            case .failed(let why, let willRetry):
                await report("没抓到：\(why)\n\(willRetry ? "Mac 上会自动重试" : "可以在 Mac 上的拾藏里点重试")", context)
                return
            case .pending:
                break
            }
            let waited = Date().timeIntervalSince(start)
            if waited >= linkWait.total { return }
            if !told, waited >= linkWait.first {
                told = true
                await report("已收到链接，还在抓原文，存好再告诉你", context)
            }
            try? await Task.sleep(nanoseconds: UInt64(min(0.5, max(0.02, linkWait.first / 4)) * 1_000_000_000))
        }
    }

    static func note(_ r: EnqueueResult, detail: String) -> String {
        switch r {
        case .clipped(_, let title): return "已存到拾藏：\(detail.isEmpty ? "" : detail + "\n")「\(title)」"
        case .exists(_, let title), .highlightAdded(_, let title): return "这段已经存过了：「\(title)」"
        case .queued, .alreadyQueued: return "已收到"
        case .rejected(let why): return "没存上：\(why)"
        }
    }
}
