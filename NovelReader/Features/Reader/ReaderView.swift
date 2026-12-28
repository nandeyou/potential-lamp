import SwiftUI
import NovelKit

/// 阅读页（M3 / RD-01–RD-07；M4 听书联动）：垂直滚动、段落级 LazyVStack、字号 / 行距 / 四种主题即时生效；
/// 统一位置恢复与保存（滚动停止约 0.5 秒、切章、退出、进后台）；章首 / 章末上一章 / 下一章；
/// 错误面板（可重试或回目录）。
///
/// 听书联动（设计方案 4.5）：
/// - 顶部“听当前”先 `pauseForNavigation()`，再从首个可见段落开头开始朗读；
/// - 听书属于本书且未结束时，高亮 `TTSController.currentLocator` 所在段落；`followTTS` 为 true（默认）时自动滚动到该段；
///   用户手动滚动只把 `followTTS` 置 false（不暂停朗读），并显示“回到朗读位置”；
/// - 听书正在播放时阅读器不写位置（单写者协议，见 `ReaderViewModel.isListeningActively`）；
/// - 手动切章 / 目录跳转先暂停听书并落盘（`ReaderViewModel.goToChapter` 内处理）。
struct ReaderView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settings: ReaderSettingsStore
    @EnvironmentObject private var tts: TTSController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme

    @StateObject private var model = ReaderViewModel()
    @State private var showTOC = false
    @State private var showSettings = false
    /// 是否自动滚动跟随听书当前段（手动滚动后置 false，不暂停朗读）。
    @State private var followTTS = true
    /// 最近一次程序化滚动的时间（用于区分手动滚动与跟随滚动）。
    @State private var lastProgrammaticScrollAt = Date.distantPast

    let bookID: String

    init(bookID: String) {
        self.bookID = bookID
    }

    private var theme: ReaderTheme {
        settings.effectiveTheme(systemDark: systemColorScheme == .dark)
    }

    /// 听书当前朗读 / 暂停所在的段落下标（仅当听书会话属于本书且阅读器在同一章时非 nil）。
    private var ttsParagraphIndex: Int? {
        guard let listeningBookID = tts.book?.id, listeningBookID == bookID, tts.state != .idle else { return nil }
        guard tts.currentChapterID == model.currentChapterID, let locator = tts.currentLocator else { return nil }
        return locator.paragraphIndex
    }

    /// 听书正在朗读另一章时的章节名（用于顶部提示条）。
    private var ttsElsewhereTitle: String? {
        guard let listeningBookID = tts.book?.id, listeningBookID == bookID, tts.state != .idle else { return nil }
        guard let chapterID = tts.currentChapterID, chapterID != model.currentChapterID else { return nil }
        return tts.currentChapterTitle.isEmpty ? "其他章节" : tts.currentChapterTitle
    }

    private var isListeningHere: Bool {
        guard let listeningBookID = tts.book?.id, listeningBookID == bookID else { return false }
        return tts.state != .idle && model.phase == .loaded
    }

    var body: some View {
        Group {
            switch model.phase {
            case .idle, .loading:
                loadingView
            case .failed:
                errorView
            case .loaded:
                contentView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.background.ignoresSafeArea())
        .navigationTitle(model.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbarBackground(theme.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(theme.isDark ? .dark : .light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    listenFromVisibleParagraph()
                } label: {
                    Label("听当前", systemImage: tts.book?.id == bookID && tts.isActivelySpeaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                }
                .accessibilityLabel("听当前：从当前可见段落开始朗读")
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    showTOC = true
                } label: {
                    Image(systemName: "list.bullet")
                }
                .accessibilityLabel("目录")
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "textformat.size")
                }
                .accessibilityLabel("阅读设置")
            }
        }
        .tint(theme.isDark ? Color(red: 0.86, green: 0.73, blue: 0.55) : AppTheme.accent)
        .preferredColorScheme(settings.preferredColorScheme)
        .task {
            model.configure(environment: environment, settings: settings)
            await model.open(bookID: bookID)
        }
        .onDisappear {
            model.saveNow()
            NotificationCenter.default.post(name: .novelReaderLibraryChanged, object: nil)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase != .active {
                model.saveNow()
            }
        }
        .sheet(isPresented: $showTOC) {
            ChapterListView(model: model)
                .environmentObject(environment)
                .environmentObject(tts)
        }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsSheet()
                .environmentObject(settings)
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { model.notice != nil },
                set: { presented in
                    if !presented {
                        model.notice = nil
                    }
                }
            ),
            presenting: model.notice
        ) { _ in
            Button("知道了", role: .cancel) {}
        } message: { text in
            Text(text)
        }
    }

    // MARK: - 听书入口

    /// 顶部“听当前”：先暂停正在进行的听书（落盘），再从首个可见段落开头开始朗读。
    private func listenFromVisibleParagraph() {
        guard let currentBook = model.book, let chapterID = model.currentChapterID, model.phase == .loaded else {
            model.notice = "正文尚未加载完成，无法开始听书。"
            return
        }
        let paragraph = model.visibleParagraph
        Task {
            await tts.pauseForNavigation()
            followTTS = true
            await tts.listenFromReader(bookID: currentBook.id, chapterID: chapterID, paragraphIndex: paragraph)
        }
    }

    // MARK: - 加载中 / 失败

    private var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在加载正文…")
                .font(.footnote)
                .foregroundStyle(theme.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorView: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text("章节加载失败")
                .font(.headline)
                .foregroundStyle(theme.text)
            Text(model.errorText ?? "未知错误")
                .font(.footnote)
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.isSourceMissing
                 ? "书源已被删除：只能阅读已缓存章节，未缓存章节无法在线获取。"
                 : "只按书源规则请求公开页面，不做登录 / 验证码 / 付费绕过；失败不会被写入缓存。")
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("重试") {
                    model.retryCurrentChapter()
                }
                .buttonStyle(.borderedProminent)
                Button("打开目录") {
                    showTOC = true
                }
                .buttonStyle(.bordered)
                if model.hasPreviousChapter {
                    Button("返回上一章") {
                        model.goPreviousChapter()
                    }
                    .buttonStyle(.bordered)
                }
            }
            if !model.isSourceMissing {
                Button("刷新目录") {
                    Task { await model.refreshTOC() }
                }
                .font(.footnote)
            }
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 正文

    private var lineSpacingExtra: CGFloat {
        max(0, CGFloat(settings.fontSize) * CGFloat(settings.lineSpacing - 1.2))
    }

    private var paragraphSpacing: CGFloat {
        max(10, CGFloat(settings.fontSize) * 0.55)
    }

    private var contentView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: paragraphSpacing) {
                    chapterHeader
                    if model.isSourceMissing {
                        sourceMissingBanner
                    }
                    if let elsewhereTitle = ttsElsewhereTitle {
                        ttsElsewhereBanner(title: elsewhereTitle)
                    }
                    ForEach(model.paragraphs) { paragraph in
                        let highlighted = ttsParagraphIndex == paragraph.index
                        Text(paragraph.text)
                            .font(.system(size: CGFloat(settings.fontSize)))
                            .foregroundColor(theme.text)
                            .lineSpacing(lineSpacingExtra)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(highlighted ? theme.ttsHighlight : Color.clear)
                                    .padding(.horizontal, -6)
                                    .padding(.vertical, -3)
                            )
                            .background(
                                GeometryReader { geometry in
                                    Color.clear.preference(
                                        key: ParagraphOffsetKey.self,
                                        value: [paragraph.index: geometry.frame(in: .named("readerScroll")).minY]
                                    )
                                }
                            )
                            .id(paragraph.id)
                            .accessibilityLabel(paragraph.text)
                    }
                    chapterFooter
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 36)
            }
            .coordinateSpace(name: "readerScroll")
            .onPreferenceChange(ParagraphOffsetKey.self) { offsets in
                updateVisibleParagraph(from: offsets)
            }
            .onAppear {
                scrollToRestoreTarget(using: proxy)
            }
            .onChange(of: ttsParagraphIndex) { newIndex in
                followTTSScroll(to: newIndex, using: proxy)
            }
            .overlay(alignment: .bottom) {
                if isListeningHere, !followTTS, let ttsParagraph = ttsParagraphIndex {
                    Button {
                        jumpToTTSLocation(ttsParagraph, using: proxy)
                    } label: {
                        Label("回到朗读位置", systemImage: "location.fill")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(theme.separator, lineWidth: 0.5))
                    }
                    .padding(.bottom, 12)
                    .accessibilityLabel("回到朗读位置")
                }
            }
        }
    }

    private var chapterHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.currentChapter?.title ?? model.displayTitle)
                .font(.headline)
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text("第 \(model.chapterNumber) / \(model.chapters.count) 章")
                    .font(.caption)
                    .foregroundStyle(theme.secondaryText)
                Text(cacheLabel)
                    .font(.caption2)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(theme.separator, in: Capsule())
                if ttsParagraphIndex != nil {
                    Label(listeningBadgeText, systemImage: "speaker.wave.2.fill")
                        .font(.caption2)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(theme.separator, in: Capsule())
                }
            }
        }
        .padding(.bottom, 4)
    }

    private var listeningBadgeText: String {
        switch tts.state {
        case .playing, .loading:
            return "朗读中"
        case .paused:
            return "听书暂停"
        case .finishedBook:
            return "已听完"
        default:
            return "听书"
        }
    }

    private var cacheLabel: String {
        switch model.currentChapter?.cacheState ?? .none {
        case .cached:
            return "已缓存"
        case .failed:
            return "上次拉取失败"
        case .none:
            return "未缓存"
        }
    }

    private var sourceMissingBanner: some View {
        Text("书源已删除 · 仅可读缓存")
            .font(.caption)
            .foregroundStyle(.orange)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func ttsElsewhereBanner(title: String) -> some View {
        Button {
            if let targetID = tts.currentChapterID, let paragraph = tts.currentLocator?.paragraphIndex {
                followTTS = true
                model.followTTSChapter(chapterID: targetID, paragraphIndex: paragraph)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill")
                Text("正在听「\(title)」，点此跳转到该章")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2)
            }
            .font(.caption)
            .foregroundStyle(theme.text)
            .padding(10)
            .background(theme.ttsHighlight, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("正在听「\(title)」，点此跳转到该章")
    }

    private var chapterFooter: some View {
        VStack(spacing: 12) {
            Divider()
                .background(theme.separator)
                .padding(.top, 8)
            HStack(spacing: 12) {
                Button {
                    model.goPreviousChapter()
                } label: {
                    Label("上一章", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!model.hasPreviousChapter)

                Button {
                    model.goNextChapter()
                } label: {
                    Label("下一章", systemImage: "chevron.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.hasNextChapter)
            }
            Text(model.hasNextChapter
                 ? "接近章末会自动预取下一章并缓存（可在阅读设置中关闭）。听书播放中手动切章会先暂停听书。"
                 : "已经是最后一章。听书播放中手动切章会先暂停听书。")
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 8)
    }

    // MARK: - 可见段落、跟随朗读与恢复位置

    private func updateVisibleParagraph(from offsets: [Int: CGFloat]) {
        guard !offsets.isEmpty else { return }
        let threshold: CGFloat = 96
        var bestIndex: Int?
        var bestY = -CGFloat.greatestFiniteMagnitude
        for (index, y) in offsets where y <= threshold {
            if y > bestY {
                bestY = y
                bestIndex = index
            }
        }
        guard let bestIndex else { return }
        model.updateVisibleParagraph(bestIndex)

        // 跟随朗读中：用户手动滚动到远离朗读段落的位置 → 只停跟随，不暂停朗读
        if followTTS, let ttsParagraph = ttsParagraphIndex, tts.isActivelySpeaking, tts.book?.id == bookID {
            if Date().timeIntervalSince(lastProgrammaticScrollAt) > 0.8, abs(bestIndex - ttsParagraph) > 1 {
                followTTS = false
            }
        }
    }

    private func followTTSScroll(to newIndex: Int?, using proxy: ScrollViewProxy) {
        guard followTTS, let newIndex, tts.isActivelySpeaking, tts.book?.id == bookID, tts.currentChapterID == model.currentChapterID else { return }
        guard model.paragraphs.contains(where: { $0.id == newIndex }) else { return }
        lastProgrammaticScrollAt = Date()
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(newIndex, anchor: .center)
        }
    }

    private func jumpToTTSLocation(_ paragraph: Int, using proxy: ScrollViewProxy) {
        followTTS = true
        guard model.paragraphs.contains(where: { $0.id == paragraph }) else { return }
        lastProgrammaticScrollAt = Date()
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(paragraph, anchor: .center)
        }
    }

    private func scrollToRestoreTarget(using proxy: ScrollViewProxy) {
        let target = model.restoreParagraphTarget
        guard target > 0, model.paragraphs.contains(where: { $0.id == target }) else { return }
        lastProgrammaticScrollAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            proxy.scrollTo(target, anchor: .top)
        }
    }
}

/// 每个段落在滚动坐标系中的最小 Y 值（用于计算首个可见段落）。
private struct ParagraphOffsetKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]

    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
