import SwiftUI
import NovelKit

/// 详情页（M2）：书名 / 作者 / 简介 / 封面（失败用占位图）、目录预览与重试；底部“加入书架”入口在 M3 接入。
///
/// - 详情加载失败：错误状态 + 重试（不绕过登录 / 验证码 / 付费）；
/// - 目录加载失败：展示错误与“重试加载目录”，并禁用加入书架；
/// - 目录预览只展示前 `previewLimit` 章，完整目录与阅读在 M3 提供。
struct BookDetailView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = BookDetailViewModel()

    let source: BookSource
    let bookURL: URL
    let initialName: String
    let initialAuthor: String
    let sourceName: String

    private static let previewLimit = 30

    init(source: BookSource, bookURL: URL, initialName: String, initialAuthor: String, sourceName: String) {
        self.source = source
        self.bookURL = bookURL
        self.initialName = initialName
        self.initialAuthor = initialAuthor
        self.sourceName = sourceName
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard
                tocCard
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { bottomBar }
        .task(id: bookURL) {
            await model.load(source: source, bookURL: bookURL, engine: environment.engine)
        }
    }

    // MARK: - 展示字段

    private var displayName: String {
        if let name = model.detail?.name, !name.isEmpty {
            return name
        }
        return initialName.isEmpty ? "书籍详情" : initialName
    }

    private var displayAuthor: String {
        if let author = model.detail?.author, !author.isEmpty {
            return author
        }
        return initialAuthor.isEmpty ? "作者未知" : initialAuthor
    }

    // MARK: - 头部卡片

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                coverView
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayName)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(displayAuthor)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("来源：\(sourceName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("站点：\(bookURL.host ?? "—")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            detailSection
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
        )
    }

    private var coverView: some View {
        Group {
            if let url = model.detail?.coverURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case let .success(image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    case .empty:
                        ZStack {
                            Color(uiColor: .tertiarySystemFill)
                            ProgressView()
                        }
                    case .failure:
                        coverPlaceholder
                    @unknown default:
                        coverPlaceholder
                    }
                }
            } else {
                coverPlaceholder
            }
        }
        .frame(width: 84, height: 116)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityLabel("封面")
    }

    private var coverPlaceholder: some View {
        ZStack {
            LinearGradient(
                colors: [AppTheme.accent.opacity(0.35), AppTheme.accent.opacity(0.12)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "book.closed.fill")
                .font(.title2)
                .foregroundStyle(AppTheme.accent)
        }
    }

    @ViewBuilder
    private var detailSection: some View {
        switch model.detailPhase {
        case .idle, .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载详情…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .failed:
            VStack(alignment: .leading, spacing: 8) {
                Text("详情加载失败：\(model.detailError ?? "未知原因")")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task {
                        await model.load(source: source, bookURL: bookURL, engine: environment.engine)
                    }
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                Text("只按书源规则解析公开页面，不做登录 / 验证码 / 付费绕过。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .loaded:
            if let intro = model.detail?.intro, !intro.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("简介")
                        .font(.footnote.weight(.semibold))
                    Text(intro)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("简介为空（书源的 intro 规则没有匹配到内容）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 目录卡片

    private var tocCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("目录预览")
                    .font(.headline)
                Spacer()
                if model.tocPhase == .loaded {
                    Text("\(model.toc.count) 章")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            tocSection
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
        )
    }

    @ViewBuilder
    private var tocSection: some View {
        switch model.tocPhase {
        case .idle:
            Text(model.detailPhase == .loaded ? "正在准备加载目录…" : "详情加载成功后可查看目录预览。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                Text("正在加载目录…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .failed:
            VStack(alignment: .leading, spacing: 8) {
                Text("目录加载失败：\(model.tocError ?? "未知原因")")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task {
                        await model.retryTOC(source: source, engine: environment.engine)
                    }
                } label: {
                    Label("重试加载目录", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                Text("目录加载失败时不能加入书架，避免写入不完整的目录。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .loaded:
            tocList(Array(model.toc.prefix(Self.previewLimit)))
        }
    }

    private func tocList(_ entries: [TOCEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(entries.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, alignment: .trailing)
                    Text(entries[index].name)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                if index < entries.count - 1 {
                    Divider()
                }
            }
            if model.toc.count > Self.previewLimit {
                Text("仅预览前 \(Self.previewLimit) 章（共 \(model.toc.count) 章）；完整目录与阅读在 M3 提供。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
    }

    // MARK: - 底部操作栏

    private var bottomBar: some View {
        VStack(spacing: 6) {
            Button {
                // M3 接入：单事务写入 Book + 全部 Chapter（重复点击幂等）
            } label: {
                Label("加入书架（M3 接入）", systemImage: "plus.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(true)
            .accessibilityHint("加入书架与阅读器将在 M3 提供")

            Text(model.canAddToBookshelf
                 ? "详情与目录已解析完成；加入书架与阅读器将在 M3 接入。"
                 : "目录尚未成功加载：目录加载失败时“加入书架”不可用，请先重试目录。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }
}
