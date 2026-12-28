import SwiftUI
import NovelKit

/// 最近阅读行（每书一行，按最近阅读 / 听书时间倒序）。
struct HistoryRowModel: Identifiable {
    let history: ReadingHistory
    let book: Book
    let listening: ListeningProgress?

    var id: String { history.id }
    var bookTitle: String { book.title }
    var sourceName: String { book.sourceName }
    var chapterLabel: String {
        "第 \(history.chapterIndex + 1) 章 · \(history.chapterTitle)"
    }
    var hasListeningProgress: Bool { listening?.lastPlayedAt != nil }
}

/// 最近阅读视图模型（HC-01）：清空历史只删 `reading_history`，不影响书架、进度与缓存。
@MainActor
final class HistoryViewModel: ObservableObject {

    @Published private(set) var rows: [HistoryRowModel] = []
    @Published var notice: String?

    func reload(environment: AppEnvironment) {
        guard let historyRepo = environment.history, let books = environment.books else {
            rows = []
            return
        }
        do {
            let list = try historyRepo.fetchAll()
            var result: [HistoryRowModel] = []
            for item in list {
                guard let book = try books.fetch(id: item.bookID) else { continue }
                let listening = try? environment.progress?.fetchListeningProgress(bookID: item.bookID)
                result.append(HistoryRowModel(history: item, book: book, listening: listening ?? nil))
            }
            rows = result
        } catch {
            notice = SourceDisplay.errorText(error)
        }
    }

    func clearAll(environment: AppEnvironment) {
        guard let historyRepo = environment.history else { return }
        do {
            let removed = try historyRepo.clear()
            reload(environment: environment)
            notice = removed > 0
                ? "已清空最近阅读历史（\(removed) 条）；书架、阅读进度与缓存不受影响。"
                : "最近阅读历史本来就是空的。"
        } catch {
            notice = "清空历史失败：\(SourceDisplay.errorText(error))"
        }
    }
}

/// 最近阅读页（HC-01）：显示书名、章节名、时间、来源；点击打开该书并恢复到统一位置；支持清空历史（不影响书架与进度）。
struct HistoryView: View {

    @EnvironmentObject private var environment: AppEnvironment
    @StateObject private var model = HistoryViewModel()
    @State private var showClearConfirm = false

    var body: some View {
        Group {
            if model.rows.isEmpty {
                VStack(spacing: 12) {
                    ErrorStateView(
                        title: "还没有阅读记录",
                        message: "打开一本书开始阅读或听书后，这里会按最近时间显示每本书的阅读位置。",
                        systemImage: "clock.arrow.circlepath"
                    )
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, AppTheme.pagePadding)
                .padding(.top, 24)
            } else {
                List {
                    Section {
                        ForEach(model.rows) { row in
                            NavigationLink {
                                ReaderView(bookID: row.book.id)
                            } label: {
                                rowView(row)
                            }
                        }
                    } header: {
                        Text("共 \(model.rows.count) 本 · 按最近阅读 / 听书时间倒序")
                    } footer: {
                        Text("点一行打开这本书并恢复到统一位置；清空历史只删除最近阅读列表，不影响书架、阅读进度与缓存。")
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("最近阅读")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("清空", role: .destructive) {
                    showClearConfirm = true
                }
                .disabled(model.rows.isEmpty)
            }
        }
        .onAppear {
            model.reload(environment: environment)
        }
        .confirmationDialog("清空最近阅读历史？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) {
                model.clearAll(environment: environment)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只清空最近阅读列表；书架、章节缓存、阅读进度与听书进度都会保留。")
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

    private func rowView(_ row: HistoryRowModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(row.bookTitle)
                    .font(.headline)
                    .lineLimit(1)
                if row.hasListeningProgress {
                    Image(systemName: "headphones")
                        .font(.caption)
                        .foregroundStyle(.purple)
                }
                Spacer(minLength: 0)
                Text(Self.timeText(row.history.readAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(row.chapterLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text("来源：\(row.sourceName)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    private static func timeText(_ timestamp: Double) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        return timeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private static let timeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }()
}
