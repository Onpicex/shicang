import SwiftUI
import AppKit
import ShicangCore

// MARK: 让 AI 重新规划分类表

/// 一次「重新规划分类表」：AI 出方案 → 用户在预览里改 → 采用（写分类表＋全部重新分类）
@MainActor @Observable
final class ReplanSession: Identifiable {
    enum Phase: Equatable { case thinking, ready, applying, failed(String) }
    let id = UUID()
    var phase: Phase = .thinking
    var plan = TaxonomyPlan(items: [], removals: [], reason: "")
    var articleCount = 0
    @ObservationIgnored var task: Task<Void, Never>?
}

extension AppModel {
    var canReclassify: Bool { reclassifyBlocker == nil }

    /// 现在不能重新分类的原因；nil＝可以
    var reclassifyBlocker: String? {
        if !aiReady { return "AI 平台还没设置好，先到「设置 › AI 分类」里选平台、填密钥。" }
        if !classifyEnabled { return "「收藏后自动分类」关着，先到「设置 › AI 分类」里打开。" }
        if articles.isEmpty { return "文件库里还没有文章。" }
        return nil
    }

    /// 主窗口里的「全部重新分类…」：先问一句
    func askReclassifyAll() {
        showMainWindow()
        if let why = reclassifyBlocker { notice = why; return }
        confirmReclassifyAll = true
    }

    func startReplan() {
        showMainWindow()
        if let why = reclassifyBlocker { notice = why; return }
        replan?.task?.cancel()
        let s = ReplanSession()
        s.articleCount = articles.count
        replan = s
        runReplan(s)
    }

    func runReplan(_ s: ReplanSession) {
        s.task?.cancel()
        s.phase = .thinking
        let list = articles, tax = taxonomy
        guard let client = AIClient(secrets: loadSecrets(), timeout: 180) else {
            s.phase = .failed("AI 平台还没设置好，先到「设置 › AI 分类」里填好")
            return
        }
        AppLog.shared.say("规划分类表：发 \(min(list.count, TaxonomyPlanner.articleLimit)) 篇的标题和摘要给 \(client.platformName)")
        s.task = Task {
            do {
                let plan = try await TaxonomyPlanner.propose(articles: list, taxonomy: tax, client: client)
                guard !Task.isCancelled else { return }
                s.plan = plan
                s.phase = .ready
                AppLog.shared.say("规划分类表：方案 \(plan.items.count) 类（新增 \(plan.items.filter(\.isNew).count)、改名 \(plan.items.filter(\.renamed).count)、去掉 \(plan.removals.count)）| \(plan.model)")
            } catch {
                guard !Task.isCancelled else { return }
                let msg = (error as? AIError)?.description ?? Extractors.classify(error).message
                s.phase = .failed(msg)
                AppLog.shared.say("规划分类表失败：\(msg)")
            }
        }
    }

    func cancelReplan() {
        replan?.task?.cancel()
        replan = nil
    }

    /// 采用方案：写分类表，然后全部重新分类
    func applyReplan(_ s: ReplanSession) {
        guard s.phase == .ready, s.plan.problem() == nil else { return }
        s.phase = .applying
        let plan = s.plan
        Task {
            do {
                try await processor.index.applyPlan(plan)
                AppLog.shared.say("采用新分类表：\(plan.items.map(\.name).joined(separator: "、"))")
                await reload()
                if case .category(let id)? = sidebar, taxonomy.category(id)?.isActive != true { selectSidebar(.all) }
                replan = nil
                reclassifyAll()
            } catch {
                s.phase = .failed("没写进去：\(error)")
            }
        }
    }

    func showMainWindow() {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true || $0.title == "拾藏" }?.makeKeyAndOrderFront(nil)
    }
}

struct ReplanSheet: View {
    @Environment(AppModel.self) private var model
    let session: ReplanSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("让 AI 重新规划分类表").font(.title3.weight(.semibold))
            switch session.phase {
            case .thinking:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("\(model.aiPlatform) 正在读 \(min(session.articleCount, TaxonomyPlanner.articleLimit)) 篇文章的标题和摘要，一般要半分钟到一分钟…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
                HStack { Spacer(); Button("取消", role: .cancel) { model.cancelReplan() }.keyboardShortcut(.cancelAction) }
            case .failed(let why):
                Label(why, systemImage: "xmark.circle").foregroundStyle(.red)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                HStack {
                    Spacer()
                    Button("关闭", role: .cancel) { model.cancelReplan() }.keyboardShortcut(.cancelAction)
                    Button("再试一次") { model.runReplan(session) }
                }
            case .ready, .applying:
                planView
            }
        }
        .padding(20)
        .frame(width: 680)
    }

    @ViewBuilder private var planView: some View {
        @Bindable var s = session
        let problem = s.plan.problem()
        if !s.plan.reason.isEmpty {
            Text(s.plan.reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Text("名字和说明都可以直接改；说明会发给 AI，写清边界它分得更准。不想要的分类点右边的减号。")
            .font(.caption).foregroundStyle(.secondary)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach($s.plan.items) { $it in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        badge(it).frame(width: 44, alignment: .leading)
                        VStack(alignment: .leading, spacing: 3) {
                            TextField("分类名", text: $it.name).textFieldStyle(.roundedBorder).frame(width: 190)
                            if it.renamed { Text("原「\(it.oldName ?? "")」").font(.caption2).foregroundStyle(.secondary) }
                        }
                        TextField("说明（收什么、不收什么）", text: $it.note, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...4)
                        Button { s.plan.remove(it.key) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("不要这个分类").disabled(s.plan.items.count <= 1)
                    }
                }
                HStack(spacing: 8) {
                    Text("保留").font(.caption).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                    Text("其他").foregroundStyle(.secondary)
                    Text("都不贴切的文章放这里，始终保留").font(.caption).foregroundStyle(.tertiary)
                }
                if !s.plan.removals.isEmpty {
                    Divider().padding(.vertical, 2)
                    ForEach(s.plan.removals) { r in
                        HStack(spacing: 8) {
                            Text("去掉").font(.caption).foregroundStyle(.red).frame(width: 44, alignment: .leading)
                            Text(r.name).strikethrough()
                            Text("\(model.count(.category(r.id))) 篇，重新分类；分不出来的并入「\(s.plan.items.first { $0.key == r.into }?.name ?? "其他")」")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.vertical, 2).padding(.trailing, 6)
        }
        .frame(height: 380)
        .disabled(s.phase == .applying)
        if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        HStack {
            Text("采用后按新分类表把 \(model.articles.count) 篇全部重新分类（每篇几秒到十几秒）；手动指定过分类的文章不变。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            if s.phase == .applying { ProgressView().controlSize(.small) }
            Button("取消", role: .cancel) { model.cancelReplan() }.keyboardShortcut(.cancelAction)
            Button("重新规划") { model.runReplan(session) }.disabled(s.phase == .applying)
            Button("采用并重新分类") { model.applyReplan(session) }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil || s.phase == .applying || !model.canReclassify)
                .accessibilityIdentifier("replan-apply")
        }
    }

    @ViewBuilder private func badge(_ it: TaxonomyPlan.Item) -> some View {
        if it.isNew { Text("新增").font(.caption).foregroundStyle(.green) }
        else if it.renamed { Text("改名").font(.caption).foregroundStyle(.orange) }
        else { Text("沿用").font(.caption).foregroundStyle(.secondary) }
    }
}

/// 分类相关的三个动作（侧栏「分类」标题旁、列表「更多」菜单、菜单栏共用）
struct ReclassifyMenuItems: View {
    @Environment(AppModel.self) private var model

    // 不置灰：菜单栏里的项不会跟着数据刷新；条件不满足时点了会说明原因
    var body: some View {
        Button("全部重新分类…") { model.askReclassifyAll() }
        Button("让 AI 重新规划分类表…") { model.startReplan() }
        Divider()
        Button("管理分类…") { model.openSettings(.taxonomy) }
    }
}

// MARK: 翻译

struct TranslationInfo: Equatable, Sendable {
    var id = ""
    var canTranslate = false      // 正文主要不是中文
    var has = false               // 已有译文（且原文没变）
}

struct TranslateProgress: Equatable { var done = 0; var total = 0 }

extension AppModel {
    nonisolated static func translationInfo(paths: Paths, id: String) -> TranslationInfo {
        let dir = paths.folder(for: id)
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("article.json")),
              let art = try? Coders.decoder.decode(Article.self, from: d) else { return TranslationInfo(id: id) }
        return TranslationInfo(id: id, canTranslate: Translator.needsTranslation(art), has: TranslationStore.load(dir: dir, for: art) != nil)
    }

    /// 手动翻译一篇（不会自动翻）。译文写进文章文件夹，下次直接用
    func translate(_ id: String, force: Bool = false) {
        guard translating[id] == nil else { return }
        guard let client = AIClient(secrets: loadSecrets(), timeout: 180) else {
            notice = "AI 平台还没设置好，先到「设置 › AI 分类」里选平台、填密钥。"
            return
        }
        translating[id] = TranslateProgress()
        let paths = self.paths
        let title = summary(id)?.title ?? id
        AppLog.shared.say("翻译开始 \(id)（\(client.platformName)）| \(title.prefix(40))")
        let t0 = Date()
        Task {
            do {
                let dir = paths.folder(for: id)
                let art = try await Task.detached { () throws -> Article in
                    guard let d = await FileIO.read(dir.appendingPathComponent("article.json"), timeout: 20) else { throw AIError.badResponse("文章还没同步下来") }
                    return try Coders.decoder.decode(Article.self, from: d)
                }.value
                if !force, await Task.detached(operation: { TranslationStore.load(dir: dir, for: art) != nil }).value {
                    translating[id] = nil
                    showOriginal.remove(id)
                    translationRev += 1
                    return
                }
                let t = try await Translator.translate(art, client: client) { done, total in
                    Task { @MainActor in
                        if AppModel.shared.translating[id] != nil { AppModel.shared.translating[id] = TranslateProgress(done: done, total: total) }
                    }
                }
                try await Task.detached { try TranslationStore.write(t, dir: dir) }.value
                AppLog.shared.say(String(format: "翻译完成 %@（%@，%.1fs%@）", id, t.model, Date().timeIntervalSince(t0),
                                         t.untranslated.map { "，\($0) 段没译出来" } ?? ""))
                showOriginal.remove(id)
            } catch {
                let msg = (error as? AIError)?.description ?? Extractors.classify(error).message
                AppLog.shared.say("翻译失败 \(id)：\(msg)")
                notice = "「\(title.prefix(30))」没翻译成：\(msg)"
            }
            translating[id] = nil
            translationRev += 1
        }
    }

    func toggleOriginal(_ id: String) {
        if showOriginal.contains(id) { showOriginal.remove(id) } else { showOriginal.insert(id) }
    }
}

/// 阅读器顶栏的「翻译 / 看原文 / 看译文」。只有外文文章（或已经有译文的）才出现
struct TranslateToolbarButton: View {
    @Environment(AppModel.self) private var model
    let summary: ArticleSummary
    let info: TranslationInfo

    var body: some View {
        let id = summary.id
        if let p = model.translating[id] {
            Button {} label: { Label(p.total > 1 ? "翻译中 \(p.done)/\(p.total)" : "翻译中…", systemImage: "hourglass") }
                .labelStyle(.titleAndIcon).disabled(true)
                .help("正在用 \(model.aiPlatform) 翻译，译好自动换成中文")
        } else if info.id == id, info.has {
            let orig = model.showOriginal.contains(id)
            Menu {
                Button("重新翻译") { model.translate(id, force: true) }.disabled(!model.aiReady)
            } label: {
                Label(orig ? "看译文" : "看原文", systemImage: "translate")
            } primaryAction: {
                model.toggleOriginal(id)
            }
            .labelStyle(.titleAndIcon)
            .help(orig ? "换成中文译文" : "换回原文")
            .accessibilityIdentifier("translate-toggle")
        } else if info.id == id, info.canTranslate {
            Button { model.translate(id) } label: { Label("翻译", systemImage: "translate") }
                .labelStyle(.titleAndIcon)
                .disabled(!model.aiReady)
                .help(model.aiReady ? "用 \(model.aiPlatform) 把这篇译成中文（译文会存下来，下次不用重翻）" : "先在设置里填好 AI 平台")
                .accessibilityIdentifier("translate")
        }
    }
}
