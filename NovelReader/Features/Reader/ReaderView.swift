import SwiftUI
import NovelKit

/// 阅读页（M3 / 设计方案 RD-01–RD-07）：垂直滚动、段落级 LazyVStack、字号 / 行距 / 四种主题即时生效；
/// 统一位置恢复与保存（滚动停止约 0.5 秒、切章、退出、进后台）；章首 / 章末上一章 / 下一章；
/// 错误面板（可重试或回目录）；顶部“听当前”为 M4 听书占位入口。
struct ReaderView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settings: ReaderSettingsStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme

    @StateObject private var model = ReaderViewModel()
    @State private var showTOC = false
    @State private var showSettings = false

    let bookID: String

    init(bookID: String) {
        self.bookID = bookID
    }

    private var theme: ReaderTheme {
        settings.effectiveTheme(systemDark: systemColorScheme == .dark)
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
        .toolbarBackground(theme.background, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(theme.isDark ? .dark : .light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    model.notice = "听书功能将在 M4 接入：届时从当前可见段落开始朗读。"
                } label: {
                    Label("听当前", systemImage: "speaker.wave.2")
                }
                .accessibilityLabel("听当前（M4 接入）")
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
                    ForEach(model.paragraphs) { paragraph in
                        Text(paragraph.text)
                            .font(.system(size: CGFloat(settings.fontSize)))
                            .foregroundColor(theme.text)
                            .lineSpacing(lineSpacingExtra)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .id(paragraph.id)
                            .background(
                                GeometryReader { geometry in
                                    Color.clear.preference(
                                        key: ParagraphOffsetKey.self,
                                        value: [paragraph.index: geometry.frame(in: .named("readerScroll")).minY]
                                    )
                                }
                            )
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
            }
        }
        .padding(.bottom, 4)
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
                 ? "接近章末会自动预取下一章并缓存（可在阅读设置中关闭）。"
                 : "已经是最后一章。")
                .font(.caption2)
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 8)
    }

    // MARK: - 可见段落与恢复位置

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
        if let bestIndex {
            model.updateVisibleParagraph(bestIndex)
        }
    }

    private func scrollToRestoreTarget(using proxy: ScrollViewProxy) {
        let target = model.restoreParagraphTarget
        guard target > 0, model.paragraphs.contains(where: { $0.id == target }) else { return }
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
