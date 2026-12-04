import SwiftUI
import AppKit
import CoreImage.CIFilterBuiltins
import ShicangCore

/// 扫码连接微信机器人的过程（设置页「微信」里用）
@MainActor @Observable
final class BotLink {
    enum Phase: Equatable {
        case idle
        case loading                    // 正在要二维码
        case showing                    // 二维码已显示，等扫
        case scanned                    // 已扫码，等手机上确认
        case needCode(wrong: Bool)      // 手机上显示了一串数字，要在这里填
        case failed(String)
    }
    var phase: Phase = .idle
    var qr: NSImage?
    var code = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var submitted: String?

    var active: Bool { phase != .idle }

    func start() {
        task?.cancel()
        phase = .loading
        qr = nil; code = ""; submitted = nil
        task = Task { await run() }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
        qr = nil
    }

    func submitCode() {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty else { return }
        submitted = c
        phase = .scanned
    }

    private func run() async {
        do {
            var (ticket, url) = try await BotAPI.loginQR()
            guard !Task.isCancelled else { return }
            qr = Self.qrImage(url)
            phase = .showing
            var base = BotAPI.defaultBase
            var refreshes = 0
            var sent: String?
            while !Task.isCancelled {
                // 要配对数字时停在这里等用户填
                if case .needCode = phase {
                    try await Task.sleep(for: .milliseconds(300))
                    continue
                }
                sent = submitted
                submitted = nil
                let st = try await BotAPI.loginStatus(qrcode: ticket, base: base, code: sent)
                guard !Task.isCancelled else { return }
                switch st {
                case .waiting: break
                case .scanned: phase = .scanned
                case .needCode: code = ""; phase = .needCode(wrong: sent != nil)
                case .redirect(let b): base = b
                case .alreadyBound:
                    phase = .failed("这个微信已经连接过了。先在微信里解除，或在这里断开后再试")
                    return
                case .expired, .blocked:
                    refreshes += 1
                    guard refreshes <= 3 else { phase = .failed("二维码多次过期，稍后再试"); return }
                    (ticket, url) = try await BotAPI.loginQR()
                    qr = Self.qrImage(url)
                    base = BotAPI.defaultBase
                    phase = .showing
                case .confirmed(let c):
                    try await AppModel.shared.bot.connect(c)
                    AppLog.shared.say("微信机器人：扫码连接成功")
                    phase = .idle
                    qr = nil
                    return
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(Extractors.classify(error).message)
        }
    }

    static func qrImage(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 200, height: 200))
    }
}

/// 设置 ›「微信」：扫码连接机器人，之后在微信里发给它的聊天记录自动存进文件库
struct WeChatSettings: View {
    @Environment(AppModel.self) private var model
    @State private var confirmDisconnect = false

    var body: some View {
        let st = model.botStatus
        let link = model.botLink
        Form {
            Section {
                LabeledContent("状态") { statusView(st) }
                if let at = st.connectedAt, st.state != .off {
                    LabeledContent("连接时间") { Text(at.formatted(date: .abbreviated, time: .shortened)) }
                }
                if let note = st.lastNote, let at = st.lastSavedAt {
                    LabeledContent("最近一次") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(note).multilineTextAlignment(.trailing).lineLimit(3)
                            Text(at.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !link.active {
                    HStack {
                        Spacer()
                        switch st.state {
                        case .off:
                            Button("连接微信…") { link.start() }.accessibilityIdentifier("bot-connect")
                        case .expired:
                            Button("重新扫码…") { link.start() }
                            Button("断开") { confirmDisconnect = true }
                        case .running, .failing:
                            Button("断开连接…") { confirmDisconnect = true }.accessibilityIdentifier("bot-disconnect")
                        }
                    }
                }
            } footer: {
                Text("只有扫码的这台 Mac 负责接收；凭据只存在本机，不进 iCloud。内容从腾讯的机器人接口直接到这台 Mac，不经过别的服务器。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if link.active { Section { linkView(link) } }
            Section("怎么用") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 在微信里长按一条消息 → 多选 → 选好后点「复制」。")
                    Text("2. 打开和机器人的对话，粘贴，发送。手机、电脑都一样。")
                    Text("3. 几秒内连续发来的内容存成一条，机器人会回一句存了什么。")
                }
                Text("文字、图片、文件、链接卡片都能存；图片是微信压缩过的版本，视频和语音不存。单独发一个链接会抓原文，单独发一段文字会存成剪藏。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 620)     // 不定高时窗口只有 450，「怎么用」和二维码会被裁掉
        .onDisappear { if link.active { link.cancel() } }
        .confirmationDialog("断开微信机器人？", isPresented: $confirmDisconnect) {
            Button("断开", role: .destructive) { Task { await model.bot.disconnect() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这台 Mac 不再接收，本机凭据会删掉；已经存下的内容不受影响。之后要用需要重新扫码。")
        }
    }

    @ViewBuilder private func statusView(_ st: BotStatus) -> some View {
        switch st.state {
        case .off: Text("未连接").foregroundStyle(.secondary)
        case .running: Label("已连接，正在接收", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .expired: Label("登录已过期，需要重新扫码", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .failing(let why):
            VStack(alignment: .trailing, spacing: 2) {
                Label("连不上，会自动重试", systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                Text(why).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    @ViewBuilder private func linkView(_ link: BotLink) -> some View {
        @Bindable var link = link
        VStack(spacing: 10) {
            switch link.phase {
            case .idle: EmptyView()
            case .loading:
                ProgressView().controlSize(.small)
                Text("正在取二维码…").foregroundStyle(.secondary)
            case .showing, .scanned:
                if let img = link.qr {
                    Image(nsImage: img).interpolation(.none).resizable().frame(width: 180, height: 180)
                        .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .opacity(link.phase == .scanned ? 0.35 : 1)
                        .accessibilityIdentifier("bot-qr")
                }
                Text(link.phase == .scanned ? "已扫码，请在手机上确认" : "用手机微信「扫一扫」扫这个二维码")
            case .needCode(let wrong):
                Text(wrong ? "数字不对，请重新输入" : "输入手机微信上显示的数字").foregroundStyle(wrong ? .red : .primary)
                HStack {
                    TextField("配对数字", text: $link.code).frame(width: 120).onSubmit { link.submitCode() }
                    Button("确定") { link.submitCode() }.disabled(link.code.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            case .failed(let why):
                Label(why, systemImage: "xmark.circle").foregroundStyle(.red)
                Button("再试一次") { link.start() }
            }
            Button("取消") { link.cancel() }.controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
}
