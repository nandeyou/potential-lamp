import Foundation
import NovelKit

/// 阅读器段落（下标即 `paragraph_index`，与 `Cache.content` 的 `Paragraphs.split` 一一对应）。
struct ReaderParagraph: Identifiable, Equatable, Sendable {
    let index: Int
    let text: String

    var id: Int { index }
}

/// 阅读器视图模型（M3 / 设计方案 RD-01–RD-07、TO-04）：
/// - 进入时从 `ReadingProgress` 恢复统一位置（章节 + 段落），必要时先拉取并缓存正文（缓存优先）；
/// - 滚动停止约 0.5 秒、切章、退出、进后台时保存位置（章节 ID、章序、首个可见段落、offset = 0，`lastMode = read`），
///   同时由 `ProgressRepository.updateLocator` 更新 `book.last_opened_at`、`ReadingHistory` 与听书位置镜像；
/// - 手动切章先落盘再切到新章章首；接近章末时预取下一章（默认开启），并按缓存上限做 LRU 淘汰（当前书受保护）；
/// - 刷新目录：调用引擎拉取新目录并由 `LibraryService.refreshTOC` 按 URL 保留章节 ID 与缓存；
///   当前阅读章节被移除时回退到最近章节并提示；
/// - 书源被删除时 `isSourceMissing == true`：已缓存章节可读，未缓存章节显示书源缺失错误。
@MainActor
final class ReaderViewModel: ObservableObject {

    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    @Published private(set) var book: Book?
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var currentChapterID: String?
    @Published private(set) var paragraphs: [ReaderParagraph] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var errorText: String?
    @Published private(set) var fromCache = false
    @Published private(set) var isRefreshingTOC = false
    /// 正文加载完成后需要滚动到的段落下标（恢复位置用；视图在 ScrollView 出现时读取一次）。
    @Published private(set) var restoreParagraphTarget: Int = 0
    @Published var notice: String?

    private weak var environment: AppEnvironment?
    private weak var settings: ReaderSettingsStore?
    private var chapterRepo: ChapterRepository?
    private var progressRepo: ProgressRepository?

    private var generation = 0
    private var pendingSaveTask: Task<Void, Never>?
    private var currentVisibleParagraph = 0

    // MARK: - 派生属性

    var currentChapter: Chapter? {
        guard let id = currentChapterID else { return nil }
        return chapters.first { $0.id == id }
    }

    var currentIndex: Int? {
        guard let id = currentChapterID else { return nil }
        return chapters.firstIndex { $0.id == id }
    }

    var chapterNumber: Int {
        (currentIndex ?? 0) + 1
    }

    var hasPreviousChapter: Bool {
        guard let index = currentIndex else { return false }
        return index > 0
    }

    var hasNextChapter: Bool {
        guard let index = currentIndex else { return false }
        return index + 1 < chapters.count
    }

    /// 书源已被删除（`book.source_id` 被外键置空）：仅可读缓存。
    var isSourceMissing: Bool {
        guard let book else { return false }
        return book.sourceID == nil
    }

    var displayTitle: String {
        if let chapter = currentChapter, !chapter.title.isEmpty {
            return chapter.title
        }
        return book?.title ?? "阅读"
    }

    // MARK: - 与听书（M4）的单写者协议

    private var tts: TTSController? { environment?.tts }

    /// 听书正在播放 / 加载同一本书：此时 TTS 是位置的唯一写者，阅读器不写位置（手动滚动只停跟随，不覆盖听书进度）。
    var isListeningActively: Bool {
        guard let tts, let book else { return false }
        return tts.book?.id == book.id && tts.isActivelySpeaking
    }

    /// 听书会话（播放 / 暂停 / 启动恢复的暂停态）属于当前书。
    var hasListeningSession: Bool {
        guard let tts, let book else { return false }
        return tts.book?.id == book.id && tts.state != .idle
    }

    // MARK: - 装配与打开

    func configure(environment: AppEnvironment, settings: ReaderSettingsStore) {
        self.environment = environment
        self.settings = settings
        self.chapterRepo = environment.chapters
        self.progressRepo = environment.progress
    }

    /// 打开书：加载书籍、目录与统一位置所在章节。
    func open(bookID: String) async {
        guard let environment, let books = environment.books, let chaptersRepo = environment.chapters, let progressRepo = environment.progress else {
            phase = .failed
            errorText = "本地数据不可用，无法打开书籍。"
            return
        }
        self.chapterRepo = chaptersRepo
        self.progressRepo = progressRepo

        guard let loadedBook = try? books.fetch(id: bookID) else {
            phase = .failed
            errorText = "未找到这本书（可能已从书架删除）。"
            return
        }
        book = loadedBook
        let list: [Chapter]
        do {
            list = try chaptersRepo.fetch(bookID: bookID)
        } catch {
            phase = .failed
            errorText = SourceDisplay.errorText(error)
            return
        }
        chapters = list
        guard !list.isEmpty else {
            phase = .failed
            errorText = "这本书没有可阅读的章节（目录为空），请返回详情页刷新目录后重新加入。"
            return
        }

        let reading = try? progressRepo.fetchReadingProgress(bookID: bookID)
        let targetID: String
        let targetParagraph: Int
        // 听书会话（播放 / 暂停 / 启动恢复）属于这本书时，阅读器打开在听书所在章节与段落
        if let locator = tts?.currentLocator, tts?.book?.id == bookID, tts?.state != .idle, list.contains(where: { $0.id == locator.chapterID }) {
            targetID = locator.chapterID
            targetParagraph = max(0, locator.paragraphIndex)
        } else if let reading, list.contains(where: { $0.id == reading.chapterID }) {
            targetID = reading.chapterID
            targetParagraph = max(0, reading.paragraphIndex)
        } else {
            targetID = list[0].id
            targetParagraph = 0
        }
        await loadChapter(chapterID: targetID, restoreParagraph: targetParagraph)
    }

    // MARK: - 章节加载

    private func loadChapter(chapterID: String, restoreParagraph: Int) async {
        guard let environment, let currentBook = book, let contentService = environment.contentService, let chaptersRepo = chapterRepo, let progressRepo = progressRepo else {
            phase = .failed
            errorText = "章节服务不可用，无法加载正文。"
            return
        }
        guard let index = chapters.firstIndex(where: { $0.id == chapterID }) else {
            phase = .failed
            errorText = "章节不存在（可能目录已刷新），请返回目录后重试。"
            return
        }

        generation += 1
        let token = generation
        currentChapterID = chapterID
        phase = .loading
        errorText = nil
        paragraphs = []
        fromCache = false
        let targetParagraph = max(0, restoreParagraph)
        restoreParagraphTarget = targetParagraph
        currentVisibleParagraph = targetParagraph

        do {
            let now = Date().timeIntervalSince1970
            let loaded = try await contentService.loadChapter(
                bookID: currentBook.id,
                chapterID: chapterID,
                allowNetwork: true,
                now: now
            )
            guard token == generation else { return }
            paragraphs = loaded.paragraphs.enumerated().map { ReaderParagraph(index: $0.offset, text: $0.element) }
            fromCache = loaded.fromCache
            if let idx = chapters.firstIndex(where: { $0.id == chapterID }) {
                chapters[idx] = loaded.chapter
            }
            phase = .loaded

            // 打开书 / 切章后写统一位置与历史（章节、章序、段落、offset 0、mode = read）；
            // 听书正在播放同一本书时不写，避免与 TTS 的 .listen 写入互相覆盖。
            let clamped = min(targetParagraph, max(paragraphs.count - 1, 0))
            currentVisibleParagraph = clamped
            restoreParagraphTarget = clamped
            if !isListeningActively {
                _ = try? progressRepo.updateLocator(
                    bookID: currentBook.id,
                    locator: ReadingLocator(chapterID: chapterID, chapterIndex: index, paragraphIndex: clamped, utf16Offset: 0),
                    mode: .read,
                    at: Date().timeIntervalSince1970
                )
            }
            enforceCacheLimit(protectedBookID: currentBook.id)
            prefetchNextIfNeeded(currentIndex: index, visibleParagraph: clamped)
        } catch {
            guard token == generation else { return }
            if Self.isCancellation(error) { return }
            phase = .failed
            errorText = SourceDisplay.errorText(error)
            if let list = try? chaptersRepo.fetch(bookID: currentBook.id) {
                chapters = list
            }
        }
    }

    /// 重试当前章。
    func retryCurrentChapter() {
        guard let id = currentChapterID else { return }
        Task {
            await loadChapter(chapterID: id, restoreParagraph: lastKnownParagraph())
        }
    }

    // MARK: - 位置保存（滚动停止 0.5 秒防抖）

    /// 视图回报当前首个可见段落。
    func updateVisibleParagraph(_ index: Int) {
        guard phase == .loaded, index >= 0, index < paragraphs.count else { return }
        currentVisibleParagraph = index
        scheduleSave()
    }

    private func scheduleSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNow(triggerPrefetch: true)
        }
    }

    /// 立即保存当前位置（退出阅读器、进后台、切章前调用）；仅在正文已加载时写入，避免把失败章节写成进度。
    func saveNow(triggerPrefetch: Bool = false) {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        // 听书正在播放 / 加载同一本书：阅读器不写位置（单写者协议），避免旧段落覆盖听书进度
        guard !isListeningActively else { return }
        guard phase == .loaded,
              let currentBook = book,
              let chapterID = currentChapterID,
              let index = chapters.firstIndex(where: { $0.id == chapterID }),
              let progressRepo = progressRepo else {
            return
        }
        let paragraph = lastKnownParagraph()
        _ = try? progressRepo.updateLocator(
            bookID: currentBook.id,
            locator: ReadingLocator(chapterID: chapterID, chapterIndex: index, paragraphIndex: paragraph, utf16Offset: 0),
            mode: .read,
            at: Date().timeIntervalSince1970
        )
        if triggerPrefetch {
            prefetchNextIfNeeded(currentIndex: index, visibleParagraph: paragraph)
        }
    }

    private func lastKnownParagraph() -> Int {
        min(max(currentVisibleParagraph, 0), max(paragraphs.count - 1, 0))
    }

    /// 当前已保存的段落下标（视图滚动定位用）。
    var visibleParagraph: Int { currentVisibleParagraph }

    // MARK: - 切章

    func goToChapter(at index: Int) {
        guard index >= 0, index < chapters.count else {
            notice = "已经是第一章或最后一章。"
            return
        }
        let target = chapters[index]
        if target.id == currentChapterID, phase == .loaded {
            notice = "已经在「\(target.title)」。"
            return
        }
        saveNow()
        let currentBookID = book?.id
        let shouldPauseTTS = tts?.book?.id == currentBookID && tts?.state != .idle
        Task { [weak self] in
            guard let self else { return }
            // 手动切章 / 目录跳转：先暂停听书并落盘，再写新位置（单写者协议）
            if shouldPauseTTS, let tts = self.tts {
                await tts.pauseForNavigation()
            }
            await self.loadChapter(chapterID: target.id, restoreParagraph: 0)
        }
    }

    /// 阅读器跟随听书：切到听书正在朗读的章节与段落（不暂停听书、不写位置）。
    func followTTSChapter(chapterID: String, paragraphIndex: Int) {
        guard chapters.contains(where: { $0.id == chapterID }) else { return }
        if chapterID == currentChapterID, phase == .loaded {
            return
        }
        Task { [weak self] in
            await self?.loadChapter(chapterID: chapterID, restoreParagraph: max(0, paragraphIndex))
        }
    }

    func goPreviousChapter() {
        guard let index = currentIndex else { return }
        guard index > 0 else {
            notice = "已经是第一章。"
            return
        }
        goToChapter(at: index - 1)
    }

    func goNextChapter() {
        guard let index = currentIndex else { return }
        guard index + 1 < chapters.count else {
            notice = "已经是最后一章。"
            return
        }
        goToChapter(at: index + 1)
    }

    // MARK: - 预取与 LRU

    private func prefetchNextIfNeeded(currentIndex: Int, visibleParagraph: Int) {
        guard let environment, let currentBook = book, let contentService = environment.contentService else { return }
        guard settings?.autoPrefetchNext ?? true else { return }
        let nextIndex = currentIndex + 1
        guard nextIndex < chapters.count else { return }
        guard !paragraphs.isEmpty, visibleParagraph >= max(paragraphs.count - 5, 0) else { return }
        guard chapters[nextIndex].cacheState != .cached else { return }
        let nextID = chapters[nextIndex].id
        Task { [weak self] in
            await contentService.prefetch(bookID: currentBook.id, chapterID: nextID, now: Date().timeIntervalSince1970)
            guard let self else { return }
            self.enforceCacheLimit(protectedBookID: currentBook.id)
            if let repo = self.chapterRepo, let list = try? repo.fetch(bookID: currentBook.id) {
                self.chapters = list
            }
        }
    }

    private func enforceCacheLimit(protectedBookID: String) {
        guard let environment, let cacheService = environment.cacheService else { return }
        let limit = settings?.cacheLimitBytes ?? CacheService.defaultLimitBytes
        _ = try? cacheService.enforceLimit(maxBytes: limit, protectedBookID: protectedBookID)
    }

    // MARK: - 刷新目录（TO-04）

    /// 重新拉取目录并刷新本地章节（按 URL 保留章节 ID 与缓存；移除消失章节；进度章节被删则回退）。
    func refreshTOC() async {
        guard !isRefreshingTOC else { return }
        guard let environment, let engine = environment.engine, let library = environment.libraryService, let sourceRepo = environment.bookSources, let chaptersRepo = chapterRepo, let progressRepo = progressRepo else {
            notice = "书源引擎不可用，无法刷新目录。"
            return
        }
        guard let currentBook = book else { return }
        // 播放中禁用刷新目录（设计方案 4.5）：暂停后再刷新，下次恢复播放前 TTS 会重新读取章节快照
        if isListeningActively {
            notice = "听书播放中，请先暂停再刷新目录。"
            return
        }
        guard let tocURLString = currentBook.tocURL, let tocURL = URL(string: tocURLString) else {
            notice = "缺少目录地址（toc_url），无法刷新目录。"
            return
        }
        guard let sourceID = currentBook.sourceID else {
            notice = "书源已被删除，无法刷新目录；仅可阅读已缓存章节。"
            return
        }
        guard let source = try? sourceRepo.fetch(id: sourceID) else {
            notice = "书源已被删除，无法刷新目录；仅可阅读已缓存章节。"
            return
        }
        guard let detailURL = URL(string: currentBook.detailURL) else {
            notice = "详情页地址无效，无法刷新目录。"
            return
        }

        isRefreshingTOC = true
        defer { isRefreshingTOC = false }
        do {
            // 刷新前先保存当前阅读位置
            saveNow()
            let detail = BookDetailInfo(
                name: currentBook.title,
                author: currentBook.author ?? "",
                intro: currentBook.intro ?? "",
                coverURL: currentBook.coverURL.flatMap(URL.init(string:)),
                tocURL: tocURL,
                finalURL: detailURL
            )
            let entries = try await engine.toc(source: source, detail: detail)
            let now = Date().timeIntervalSince1970
            let result = try library.refreshTOC(
                bookID: currentBook.id,
                entries: entries,
                tocURL: tocURLString,
                now: now
            )
            book = result.book
            let list = try chaptersRepo.fetch(bookID: currentBook.id)
            chapters = list
            let addedCount = result.insertedChapterIDs.count
            let removedCount = result.removedChapterIDs.count

            if result.progressFellBack {
                let reading = try? progressRepo.fetchReadingProgress(bookID: currentBook.id)
                let targetID = reading?.chapterID ?? result.fallbackChapterID ?? list.first?.id
                if let targetID, let idx = list.firstIndex(where: { $0.id == targetID }) {
                    let paragraph = reading?.paragraphIndex ?? 0
                    notice = "目录已刷新：新增 \(addedCount) 章，移除 \(removedCount) 章。原阅读章节已不在新目录中，已回退到「\(list[idx].title)」。"
                    await loadChapter(chapterID: targetID, restoreParagraph: paragraph)
                } else {
                    notice = "目录已刷新：新增 \(addedCount) 章，移除 \(removedCount) 章。"
                }
            } else if let currentID = currentChapterID, let idx = list.firstIndex(where: { $0.id == currentID }) {
                notice = "目录已刷新：共 \(list.count) 章（新增 \(addedCount)，移除 \(removedCount)）。"
                if phase == .loaded {
                    _ = try? progressRepo.updateLocator(
                        bookID: currentBook.id,
                        locator: ReadingLocator(chapterID: currentID, chapterIndex: idx, paragraphIndex: lastKnownParagraph(), utf16Offset: 0),
                        mode: .read,
                        at: Date().timeIntervalSince1970
                    )
                }
            } else if let first = list.first {
                notice = "目录已刷新：共 \(list.count) 章（新增 \(addedCount)，移除 \(removedCount)）。"
                await loadChapter(chapterID: first.id, restoreParagraph: 0)
            }
        } catch {
            if Self.isCancellation(error) { return }
            notice = "刷新目录失败：\(SourceDisplay.errorText(error))"
        }
    }

    // MARK: - 辅助

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let appError = error as? AppError, case let .network(failure) = appError, failure.kind == .cancelled {
            return true
        }
        return false
    }
}
