import Foundation
import NovelKit

/// 详情页视图模型（M3：详情字段 + 目录预览 + 加入书架）。
///
/// - `load` 先加载详情，成功后自动加载目录；若本地已有同一本书（按 `(source_id, detail_url)` 幂等），直接标记为“已在书架”；
/// - 目录加载失败时 `canAddToBookshelf == false`（加入按钮禁用并给出重试目录）；
/// - `addToBookshelf` 通过 `LibraryService` 单事务写 Book + 全部 Chapter；失败不写入任何内容，可重试；
/// - 每次 `load` 递增 `generation`，旧的迟到结果直接丢弃。
@MainActor
final class BookDetailViewModel: ObservableObject {

    enum LoadPhase {
        case idle
        case loading
        case loaded
        case failed
    }

    enum AddPhase: Equatable {
        case idle
        case adding
        case added(bookID: String, wasExisting: Bool)
        case failed(String)
    }

    @Published private(set) var detailPhase: LoadPhase = .idle
    @Published private(set) var detail: BookDetailInfo?
    @Published private(set) var detailError: String?
    @Published private(set) var tocPhase: LoadPhase = .idle
    @Published private(set) var toc: [TOCEntry] = []
    @Published private(set) var tocError: String?
    @Published private(set) var addPhase: AddPhase = .idle
    @Published var notice: String?

    private var generation = 0

    /// 目录加载成功且非空时才允许加入书架（M2 验收：目录加载失败时禁用加入）。
    var canAddToBookshelf: Bool {
        detailPhase == .loaded && tocPhase == .loaded && !toc.isEmpty
    }

    /// 已加入书架（或本地已存在）时返回书籍 ID。
    var addedBookID: String? {
        if case let .added(bookID, _) = addPhase {
            return bookID
        }
        return nil
    }

    /// 是否在本次进入详情页前就已在书架（用于文案“已在书架”）。
    var wasExistingBook: Bool {
        if case let .added(_, wasExisting) = addPhase {
            return wasExisting
        }
        return false
    }

    var isAdding: Bool {
        if case .adding = addPhase {
            return true
        }
        return false
    }

    /// 加载详情并在成功后加载目录；`books` 非 nil 时检查本地是否已有同一本书。
    func load(
        source: BookSource,
        bookURL: URL,
        engine: BookSourceEngine?,
        books: BookRepository? = nil
    ) async {
        generation += 1
        let token = generation
        addPhase = .idle
        guard let engine else {
            detailPhase = .failed
            detailError = "书源引擎不可用（启动失败时无法联网解析）。"
            return
        }
        detailPhase = .loading
        detail = nil
        detailError = nil
        tocPhase = .idle
        toc = []
        tocError = nil
        do {
            let info = try await engine.detail(source: source, bookURL: bookURL)
            guard token == generation else { return }
            detail = info
            detailPhase = .loaded
            if let existing = try? books?.findExisting(sourceID: source.id, detailURL: info.finalURL.absoluteString) {
                addPhase = .added(bookID: existing.id, wasExisting: true)
            }
        } catch {
            guard token == generation else { return }
            detailError = SourceDisplay.errorText(error)
            detailPhase = .failed
            return
        }
        await loadTOC(source: source, engine: engine, token: token)
    }

    /// 只重试目录（详情已加载成功时）。
    func retryTOC(source: BookSource, engine: BookSourceEngine?) async {
        guard let engine, detail != nil else { return }
        await loadTOC(source: source, engine: engine, token: generation)
    }

    /// 加入书架：单事务写入 Book + 全部 Chapter，按 `(source_id, detail_url)` 幂等。
    func addToBookshelf(source: BookSource, library: LibraryService?) async {
        switch addPhase {
        case .adding, .added:
            return
        case .idle, .failed:
            break
        }
        guard detailPhase == .loaded, tocPhase == .loaded, let detail, !toc.isEmpty else {
            notice = "目录尚未成功加载，不能加入书架；请先重试目录。"
            return
        }
        guard let library else {
            addPhase = .failed("本地服务不可用，无法加入书架。")
            notice = "加入书架失败：本地服务不可用。"
            return
        }
        addPhase = .adding
        do {
            let result = try library.addToBookshelf(
                detail: detail,
                entries: toc,
                source: source,
                now: Date().timeIntervalSince1970
            )
            addPhase = .added(bookID: result.book.id, wasExisting: !result.wasInserted)
        } catch {
            let text = SourceDisplay.errorText(error)
            addPhase = .failed(text)
            notice = "加入书架失败：\(text)"
        }
    }

    private func loadTOC(source: BookSource, engine: BookSourceEngine, token: Int) async {
        guard let info = detail else { return }
        tocPhase = .loading
        toc = []
        tocError = nil
        do {
            let entries = try await engine.toc(source: source, detail: info)
            guard token == generation else { return }
            toc = entries
            tocPhase = .loaded
        } catch {
            guard token == generation else { return }
            tocError = SourceDisplay.errorText(error)
            tocPhase = .failed
        }
    }
}
