import SwiftUI
import NovelKit

/// 详情页（M3）：书名 / 作者 / 简介 / 封面（失败用占位图）、目录预览（前 20 章）与重试；
/// 底部“加入书架”单事务写入 Book + Chapters，成功后变为“开始阅读”进入阅读器。
///
/// - 详情加载失败：错误状态 + 重试（不绕过登录 / 验证码 / 付费）；
/// - 目录加载失败：展示错误与“重试加载目录”，并禁用加入书架；
/// - 已在书架的书再次进入时直接显示“已在书架 · 开始阅读”，不重复写入；
/// - 加入书架后异步缓存封面到本地 Covers 目录，失败不影响阅读。
struct BookDetailView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = BookDetailViewModel()

    let source: BookSource
    let bookURL: URL
    let initialName: String
    let initialAuthor: String
    let sourceName: String

    private static let previewLimit = 20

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
            await model.load(
                source: source,
                bookURL: bookURL,
                engine: environment.engine,
                books: environment.books
            )
        }
        .onChange(of: model.addedBookID) { bookID in
            guard bookID != nil else { return }
            Task { await cacheCoverIfNeeded() }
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
                        await model.load(
                            source: source,
                            bookURL: bookURL,
                            engine: environment.engine,
                            books: environment.books
                        )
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
                Text("暂无简介（书源的 intro 规则没有匹配到内容）。")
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
                Text("仅预览前 \(Self.previewLimit) 章（共 \(model.toc.count) 章）；完整目录在阅读器内查看。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
    }

    // MARK: - 底部操作栏

    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 6) {
            if let bookID = model.addedBookID {
                NavigationLink {
                    ReaderView(bookID: bookID)
                } label: {
                    Label("开始阅读", systemImage: "book.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Text(model.wasExistingBook
                     ? "这本书已在书架中（未重复写入）；点“开始阅读”从上次保存的位置继续。"
                     : "已加入书架；封面会在后台缓存，阅读进度与章节缓存自动保存。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Button {
                    Task {
                        await model.addToBookshelf(source: source, library: environment.libraryService)
                    }
                } label: {
                    Label(model.isAdding ? "正在加入…" : "加入书架", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!model.canAddToBookshelf || model.isAdding)
                .accessibilityHint("单事务写入书籍与全部章节；目录加载失败时不可用")

                Text(bottomHintText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var bottomHintText: String {
        if model.isAdding {
            return "正在写入书架…"
        }
        if case let .failed(message) = model.addPhase {
            return "加入书架失败：\(message)（可重试）"
        }
        return model.canAddToBookshelf
            ? "详情与目录已解析完成；加入书架会一次写入书籍与全部章节，重复加入不会产生重复书。"
            : "目录尚未成功加载：目录加载失败时“加入书架”不可用，请先重试目录。"
    }

    // MARK: - 封面缓存

    /// 加入书架后异步下载封面到本地 Covers 目录并回填 `book.cover_path`；失败保持占位图。
    private func cacheCoverIfNeeded() async {
        guard let books = environment.books, let bookID = model.addedBookID else { return }
        guard let book = try? books.fetch(id: bookID) else { return }
        if let path = book.coverPath, environment.coverStore.hasCover(fileName: path) {
            return
        }
        guard let remote = book.coverURL.flatMap(URL.init(string:)) else { return }
        let fileName = await environment.coverStore.download(from: remote)
        guard let fileName, var latest = try? books.fetch(id: bookID) else { return }
        latest.coverPath = fileName
        try? books.update(latest)
    }
}
