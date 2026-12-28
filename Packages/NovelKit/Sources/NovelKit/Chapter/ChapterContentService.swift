import Foundation

/// 一次章节正文加载的结果（缓存命中或在线拉取并写缓存后）。
public struct LoadedChapterContent: Equatable, Sendable {

    /// 章节行（在线拉取成功后为已刷新缓存状态的行）。
    public let chapter: Chapter
    /// 缓存行（命中时为读取并更新 `last_accessed_at` 后的行）。
    public let cache: Cache
    /// true 表示本次直接命中缓存，未发起网络请求。
    public let fromCache: Bool

    public init(chapter: Chapter, cache: Cache, fromCache: Bool) {
        self.chapter = chapter
        self.cache = cache
        self.fromCache = fromCache
    }

    /// 清洗后的规范正文（段落以 `\n` 分隔、无空行）。
    public var content: String { cache.content }

    /// 段落数组（统一使用 `Paragraphs.split` 切分）。
    public var paragraphs: [String] { Paragraphs.split(cache.content) }
}

/// 章节内容服务（设计方案 RD-06 / RD-07 / 2.5 / 5.2）：缓存优先、single-flight、在线拉取并写缓存、失败记录。
///
/// 行为约定：
/// 1. **缓存优先**：`cache` 存在时直接返回（命中即更新 `last_accessed_at`），不发起网络请求；
/// 2. **single-flight**：同一章节的并发请求共享同一个在途任务，不会重复拉取；
/// 3. **书源缺失兜底（SH-04）**：`book.source_id` 为 NULL 或查不到书源时，已缓存章节仍可读；
///    未缓存章节抛 `AppError.sourceMissing`，不自动重挂、不绕过；
/// 4. **在线拉取**：经 `BookSourceEngine.content` 拉取、解码、解析、清洗与校验（有效字符 ≥ 20、非登录/验证码/付费页）；
///    成功后在单个事务内写 `cache` 并同步 `chapter.cache_state = cached`；单次拉取最多 8 次 HTTP 尝试（含重试）；
/// 5. **失败只记录不写缓存**：把错误摘要（≤ 500 字符）写入 `chapter.last_error` 并置 `cache_state = failed`；
///    取消（`CancellationError` / `AppError.network(.cancelled)`）与书源缺失不记为失败；
/// 6. `allowNetwork == false` 为“仅可读缓存”模式：未命中缓存直接抛离线错误，不发起网络请求。
public actor ChapterContentService {

    /// 单次章节拉取最多允许的 HTTP 尝试次数（含重试）。
    /// 一次拉取最多 2 个请求（章节页 + `content.url` 提取器指向的正文页），`HTTPClient` 单请求最多 4 次尝试。
    public static let requestLimitPerFetch = 8

    private let engine: BookSourceEngine
    private let books: BookRepository
    private let chapters: ChapterRepository
    private let caches: CacheRepository
    private let sources: BookSourceRepository

    /// 在途任务（按章节 ID）。
    private var inFlight: [String: Task<LoadedChapterContent, Error>] = [:]

    public init(
        engine: BookSourceEngine,
        books: BookRepository,
        chapters: ChapterRepository,
        caches: CacheRepository,
        sources: BookSourceRepository
    ) {
        self.engine = engine
        self.books = books
        self.chapters = chapters
        self.caches = caches
        self.sources = sources
    }

    /// 当前在途的拉取任务数（测试探针）。
    public func inFlightCount() -> Int {
        inFlight.count
    }

    // MARK: - 读取

    /// 读取章节正文：缓存优先；未命中且允许联网时拉取并写缓存。
    ///
    /// - Throws: `AppError.sourceMissing`（书源已删除且未缓存）、`AppError.network` / `.decoding` / `.parsing` /
    ///   `.emptyContent` / `.accessRestricted` / `.unsupportedEngine`（引擎错误）、`AppError.notFound`（章节不存在或不属于该书）。
    public func loadChapter(
        bookID: String,
        chapterID: String,
        allowNetwork: Bool = true,
        now: Double = Date().timeIntervalSince1970
    ) async throws -> LoadedChapterContent {
        if let existing = inFlight[chapterID] {
            return try await existing.value
        }
        let engine = self.engine
        let books = self.books
        let chapters = self.chapters
        let caches = self.caches
        let sources = self.sources
        let task = Task<LoadedChapterContent, Error> {
            try await Self.performLoad(
                bookID: bookID,
                chapterID: chapterID,
                allowNetwork: allowNetwork,
                now: now,
                engine: engine,
                books: books,
                chapters: chapters,
                caches: caches,
                sources: sources
            )
        }
        inFlight[chapterID] = task
        defer {
            inFlight[chapterID] = nil
        }
        return try await task.value
    }

    // MARK: - 预取

    /// 预取指定章节（已有缓存则仅刷新访问时间）；失败被吞掉，不影响当前阅读。
    public func prefetch(bookID: String, chapterID: String, now: Double = Date().timeIntervalSince1970) async {
        _ = try? await loadChapter(bookID: bookID, chapterID: chapterID, allowNetwork: true, now: now)
    }

    /// 预取 `currentChapterIndex + 1` 章；不存在下一章或失败时返回 nil。
    @discardableResult
    public func prefetchNextChapter(
        bookID: String,
        currentChapterIndex: Int,
        now: Double = Date().timeIntervalSince1970
    ) async -> LoadedChapterContent? {
        guard let list = try? chapters.fetch(bookID: bookID),
              let next = list.first(where: { $0.index == currentChapterIndex + 1 }) else {
            return nil
        }
        return try? await loadChapter(bookID: bookID, chapterID: next.id, allowNetwork: true, now: now)
    }

    // MARK: - 内部实现

    private static func performLoad(
        bookID: String,
        chapterID: String,
        allowNetwork: Bool,
        now: Double,
        engine: BookSourceEngine,
        books: BookRepository,
        chapters: ChapterRepository,
        caches: CacheRepository,
        sources: BookSourceRepository
    ) async throws -> LoadedChapterContent {
        guard let chapter = try chapters.fetch(id: chapterID), chapter.bookID == bookID else {
            throw AppError.notFound(entity: "chapter", id: chapterID)
        }

        // 1) 缓存优先（命中即更新 last_accessed_at）
        if let cache = try caches.fetchHit(chapterID: chapterID, at: now) {
            return LoadedChapterContent(chapter: chapter, cache: cache, fromCache: true)
        }

        // 2) 未缓存：仅缓存模式直接返回离线错误
        guard allowNetwork else {
            throw AppError.network(
                NetworkFailure(kind: .offline, url: chapter.url, message: "离线模式（仅可读缓存）：本章尚未缓存")
            )
        }

        // 3) 找书与书源（书源被删除时只能读缓存）
        guard let book = try? books.fetch(id: bookID) else {
            throw AppError.notFound(entity: "book", id: bookID)
        }
        guard let sourceID = book.sourceID else {
            throw AppError.sourceMissing("书源已被删除，本章未缓存，无法在线获取；只能阅读已缓存章节。")
        }
        guard let source = try? sources.fetch(id: sourceID) else {
            throw AppError.sourceMissing("书源已被删除，本章未缓存，无法在线获取；只能阅读已缓存章节。")
        }
        guard let bookURL = URL(string: book.detailURL) else {
            throw AppError.parsing("详情页地址无效，无法解析章节正文：\(book.detailURL)")
        }
        guard let chapterURL = URL(string: chapter.url) else {
            throw AppError.parsing("章节地址无效，无法解析章节正文：\(chapter.url)")
        }

        // 4) 拉取并写缓存；失败只记录章节失败状态
        do {
            let budget = RequestBudget(limit: Self.requestLimitPerFetch)
            let content = try await engine.content(
                source: source,
                bookURL: bookURL,
                chapterURL: chapterURL,
                budget: budget
            )
            let cache = try caches.store(chapterID: chapterID, content: content.content, at: now)
            let refreshed = (try? chapters.fetch(id: chapterID)) ?? chapter
            return LoadedChapterContent(chapter: refreshed, cache: cache, fromCache: false)
        } catch {
            if shouldRecordFailure(error) {
                let summary = (error as? AppError)?.errorDescription ?? error.localizedDescription
                try? chapters.markFailed(chapterID: chapterID, error: summary, at: now)
            }
            throw error
        }
    }

    /// 取消与“书源缺失”不属于本章拉取失败，不写 `last_error` / `cache_state = failed`。
    static func shouldRecordFailure(_ error: Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let appError = error as? AppError {
            switch appError {
            case let .network(failure):
                return failure.kind != .cancelled
            case .sourceMissing:
                return false
            default:
                return true
            }
        }
        return true
    }
}
