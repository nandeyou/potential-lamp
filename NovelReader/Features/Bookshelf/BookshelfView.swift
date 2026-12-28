import SwiftUI
import UIKit
import NovelKit

extension Notification.Name {
    /// 书架数据发生变化（阅读器退出、加入书架、删除书、清缓存等）时发出，书架页据此刷新。
    static let novelReaderLibraryChanged = Notification.Name("NovelReaderLibraryChanged")
}

/// 书架卡片展示模型。
struct BookshelfBookModel: Identifiable {
    let book: Book
    let progress: ReadingProgress?
    let listening: ListeningProgress?
    let coverImage: UIImage?
    let sourceMissing: Bool

    var id: String { book.id }
    var percent: Double { min(max(progress?.percent ?? 0, 0), 1) }
    var percentText: String { "\(Int((percent * 100).rounded()))%" }
    var hasListeningProgress: Bool { listening?.lastPlayedAt != nil }
    var authorText: String {
        guard let author = book.author, !author.isEmpty else { return "作者未知" }
        return author
    }
}

/// 书架视图模型（M3 / 设计方案 SH-01–SH-04）：最近打开在前；卡片显示封面、标题、作者、来源、
/// 最近阅读时间、进度、听书徽标与“仅可读缓存”；删除二次确认并清理本地封面。
@MainActor
final class BookshelfViewModel: ObservableObject {

    @Published private(set) var entries: [BookshelfBookModel] = []
    @Published var notice: String?
    @Published var pendingDelete: Book?

    func reload(environment: AppEnvironment) {
        guard let books = environment.books else {
            entries = []
            return
        }
        do {
            let list = try books.fetchAll()
            entries = list.map { book in
                let progress = try? environment.progress?.fetchReadingProgress(bookID: book.id)
                let listening = try? environment.progress?.fetchListeningProgress(bookID: book.id)
                let image = book.coverPath.flatMap { environment.coverStore.loadImage(fileName: $0) }
                let sourceMissing: Bool
                if let sourceID = book.sourceID {
                    let source = (try? environment.bookSources?.fetch(id: sourceID)) ?? nil
                    sourceMissing = (source == nil)
                } else {
                    sourceMissing = true
                }
                return BookshelfBookModel(
                    book: book,
                    progress: progress ?? nil,
                    listening: listening ?? nil,
                    coverImage: image,
                    sourceMissing: sourceMissing
                )
            }
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    func requestDelete(_ book: Book) {
        pendingDelete = book
    }

    func cancelDelete() {
        pendingDelete = nil
    }

    /// 删除书：先清理本地封面文件，再删除 Book（章节 / 缓存 / 进度 / 听书 / 历史由外键级联）。
    func confirmDelete(environment: AppEnvironment) {
        guard let target = pendingDelete else { return }
        pendingDelete = nil
        environment.coverStore.remove(fileName: target.book.coverPath)
        guard let books = environment.books else { return }
        do {
            let removed = try books.delete(id: target.id)
            reload(environment: environment)
            notice = removed
                ? "已删除《\(target.title)》及其全部章节、缓存、阅读 / 听书进度与历史记录。"
                : "《\(target.title)》已不在书架中。"
        } catch {
            notice = "删除失败：\(SourceDisplay.errorText(error))"
            reload(environment: environment)
        }
    }
}

/// 书架页（M3）：固定按 `last_opened_at` 倒序；点卡片进入阅读器并恢复到统一位置；
/// 书源被删除的书显示“仅可读缓存”；删除书二次确认。
struct BookshelfView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = BookshelfViewModel()

    var body: some View {
        NavigationStack {
            Group {
                if model.entries.isEmpty {
                    ScrollView {
                        VStack(spacing: 16) {
                            ErrorStateView(
                                title: "书架还是空的",
                                message: "先在「书源」页导入并启用书源，再到「搜索」页搜索书名或作者；进入详情页后点“加入书架”，就能在这里开始阅读。",
                                systemImage: "books.vertical"
                            )
                            VStack(alignment: .leading, spacing: 6) {
                                Text("使用小贴士")
                                    .font(.footnote.weight(.semibold))
                                Text("· 点卡片继续阅读：自动回到上次保存的章节与段落。\n· 右滑卡片（或长按）选“听书”：从上次位置用系统语音继续朗读。\n· 长按或左滑卡片可删除书（二次确认，会同时清理缓存、进度与历史）。\n· 书源被删除后，已缓存章节仍可离线阅读。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, AppTheme.pagePadding)
                        .padding(.top, 24)
                    }
                } else {
                    List {
                        ForEach(model.entries) { entry in
                            NavigationLink {
                                ReaderView(bookID: entry.book.id)
                            } label: {
                                BookCardView(entry: entry, isListeningActive: isListeningActive(entry.book))
                            }
                            .listRowInsets(EdgeInsets(top: 6, leading: AppTheme.pagePadding, bottom: 6, trailing: AppTheme.pagePadding))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                Button {
                                    startListening(entry.book)
                                } label: {
                                    Label("听书", systemImage: "headphones")
                                }
                                .tint(.purple)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    model.requestDelete(entry.book)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                Button {
                                    startListening(entry.book)
                                } label: {
                                    Label("继续听书（系统语音）", systemImage: "headphones")
                                }
                                Button(role: .destructive) {
                                    model.requestDelete(entry.book)
                                } label: {
                                    Label("从书架删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("书架")
            .onAppear {
                model.reload(environment: environment)
            }
            .onReceive(NotificationCenter.default.publisher(for: .novelReaderLibraryChanged)) { _ in
                model.reload(environment: environment)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                model.reload(environment: environment)
            }
            .alert(
                "删除这本书？",
                isPresented: Binding(
                    get: { model.pendingDelete != nil },
                    set: { presented in
                        if !presented {
                            model.cancelDelete()
                        }
                    }
                ),
                presenting: model.pendingDelete
            ) { book in
                Button("删除", role: .destructive) {
                    model.confirmDelete(environment: environment)
                }
                Button("取消", role: .cancel) {
                    model.cancelDelete()
                }
            } message: { book in
                Text("将删除《\(book.title)》及其全部章节、缓存、阅读 / 听书进度与历史记录，并清理本地封面。此操作不可恢复。")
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
    }

    /// 这本书是否是当前听书会话的播放对象（用于卡片上的“正在听”徽标）。
    private func isListeningActive(_ book: Book) -> Bool {
        environment.tts.book?.id == book.id && environment.tts.hasActiveSession && environment.tts.isActivelySpeaking
    }

    /// 续听：从统一位置（阅读 / 听书共用的 locator）所在段开头开始系统语音朗读。
    /// 播放启动后根视图会显示迷你播放器，点它打开完整播放页。
    private func startListening(_ book: Book) {
        Task {
            await environment.tts.listenFromSavedPosition(bookID: book.id)
        }
    }
}

/// 书架卡片：封面（本地缓存，失败用占位图）、标题、作者、来源、最近阅读时间、阅读进度、听书徽标与“仅可读缓存”。
struct BookCardView: View {

    let entry: BookshelfBookModel
    var isListeningActive: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            cover
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.book.title)
                    .font(.headline)
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                Text("\(entry.authorText) · \(entry.book.sourceName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                badges
                progressBar
                HStack(spacing: 6) {
                    Text(entry.percentText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if let progress = entry.progress {
                        Text("· \(progress.chapterIndex + 1)/\(max(entry.book.totalChapters, 1)) 章")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Text(lastReadText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(12)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }

    private var cover: some View {
        Group {
            if let image = entry.coverImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [AppTheme.accent.opacity(0.35), AppTheme.accent.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "book.closed.fill")
                        .font(.title3)
                        .foregroundStyle(AppTheme.accent)
                }
            }
        }
        .frame(width: 62, height: 86)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 6) {
            if isListeningActive {
                badge(text: "正在听", color: .orange, systemImage: "speaker.wave.2.fill")
            }
            if entry.sourceMissing {
                badge(text: "书源已删除 · 仅可读缓存", color: .orange)
            }
            if entry.hasListeningProgress {
                badge(text: "有声进度", color: .purple, systemImage: "headphones")
            }
        }
    }

    private func badge(text: String, color: Color, systemImage: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(text)
        }
        .font(.caption2)
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: Capsule())
    }

    private var progressBar: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(AppTheme.accent)
                    .frame(width: max(geometry.size.width * CGFloat(entry.percent), entry.percent > 0 ? 4 : 0))
            }
        }
        .frame(height: 5)
        .padding(.vertical, 2)
    }

    private var lastReadText: String {
        guard let timestamp = entry.book.lastOpenedAt else {
            return "尚未阅读"
        }
        let date = Date(timeIntervalSince1970: timestamp)
        return "最近：" + Self.relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()
}
