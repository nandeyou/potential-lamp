import Foundation
import NovelKit

/// 应用级依赖装配：`AppPaths → AppDatabase → 各 Repository`，以及书源引擎
/// （`RequestScheduler → HTTPClient → BookSourceEngine → SourceTester`）、M3 的书架/缓存/章节内容服务与 M4 的听书控制器。
///
/// - 网络组件默认严格 HTTPS（`allowsInsecureHTTP == false`，对应设计方案 3.7 的默认构建；
///   只有用户自有 HTTP 域名、在 Info.plist 为它加 ATS 例外并用 `ALLOW_INSECURE_HTTP_SOURCES` 重新编译时才应放开）。
/// - 不维护登录态：`HTTPClient` 使用不持久化 Cookie / 缓存的 ephemeral 会话。
/// - 打开数据库失败不会让 App 崩溃：错误写入 `startupFailure`，由 `RootView` 展示错误状态页；此时各服务属性全部为 nil。
/// - `tts`（`TTSController`）始终存在：数据库不可用时其 `isAvailable == false`，不会开始播放。
@MainActor
final class AppEnvironment: ObservableObject {

    let database: AppDatabase?
    let bookSources: BookSourceRepository?
    let books: BookRepository?
    let chapters: ChapterRepository?
    let cache: CacheRepository?
    let progress: ProgressRepository?
    let history: HistoryRepository?

    /// 全局请求调度器（单源限速 + 全局并发 ≤ 3），所有书源共用同一个实例。
    let scheduler: RequestScheduler?
    /// 书源 HTTP 客户端（严格 HTTPS / 响应上限 5 MB / 超时与重试）。
    let httpClient: HTTPClient?
    /// 书源引擎（搜索 / 详情 / 目录 / 正文）。
    let engine: BookSourceEngine?
    /// 书源测试器（四阶段报告，只更新书源测试字段）。
    let sourceTester: SourceTester?
    /// 书架核心服务（加入书架、目录刷新）。M3 起使用。
    let libraryService: LibraryService?
    /// 缓存服务（统计、清理、LRU）。M3 起使用。
    let cacheService: CacheService?
    /// 章节正文服务（缓存优先、single-flight、在线拉取写缓存）。M3 起使用。
    let contentService: ChapterContentService?
    /// 本地封面缓存（Covers 目录）。M3 起使用。
    let coverStore: CoverStore
    /// 系统 TTS 听书控制器。M4 起使用。
    let tts: TTSController

    /// 数据库文件路径（启动失败时为 nil）。
    let databasePath: String?
    /// 打开数据库失败时的可读原因；非 nil 时根视图展示错误状态页。
    let startupFailure: String?

    init(fileManager: FileManager = .default) {
        let coverStore = CoverStore(fileManager: fileManager)
        self.coverStore = coverStore
        do {
            let url = try AppPaths.databaseURL(fileManager: fileManager)
            let database = try AppDatabase.open(at: url)
            let bookSources = BookSourceRepository(writer: database.writer)
            let books = BookRepository(writer: database.writer)
            let chapters = ChapterRepository(writer: database.writer)
            let cache = CacheRepository(writer: database.writer)
            let progress = ProgressRepository(writer: database.writer)
            let history = HistoryRepository(writer: database.writer)

            self.database = database
            self.bookSources = bookSources
            self.books = books
            self.chapters = chapters
            self.cache = cache
            self.progress = progress
            self.history = history
            self.databasePath = url.path
            self.startupFailure = nil

            let scheduler = RequestScheduler(maximumConcurrentRequests: 3)
            let client = HTTPClient(configuration: HTTPClient.Configuration(allowsInsecureHTTP: false))
            let engine = BookSourceEngine(client: client, scheduler: scheduler)
            let cacheService = CacheService(writer: database.writer)
            let contentService = ChapterContentService(
                engine: engine,
                books: books,
                chapters: chapters,
                caches: cache,
                sources: bookSources
            )
            self.scheduler = scheduler
            self.httpClient = client
            self.engine = engine
            self.sourceTester = SourceTester(engine: engine)
            self.libraryService = LibraryService(writer: database.writer)
            self.cacheService = cacheService
            self.contentService = contentService
            self.tts = TTSController(
                contentService: contentService,
                books: books,
                chapters: chapters,
                progress: progress,
                cacheService: cacheService,
                coverStore: coverStore
            )
        } catch {
            self.database = nil
            self.bookSources = nil
            self.books = nil
            self.chapters = nil
            self.cache = nil
            self.progress = nil
            self.history = nil
            self.scheduler = nil
            self.httpClient = nil
            self.engine = nil
            self.sourceTester = nil
            self.libraryService = nil
            self.cacheService = nil
            self.contentService = nil
            self.databasePath = nil
            self.startupFailure = AppError.wrapping(operation: "AppEnvironment.init", error).errorDescription
                ?? "本地数据库无法打开。"
            self.tts = TTSController(
                contentService: nil,
                books: nil,
                chapters: nil,
                progress: nil,
                cacheService: nil,
                coverStore: coverStore
            )
        }
    }

    /// 设置页展示用：数据库是否就绪。
    var storeStatusText: String {
        database == nil ? "不可用" : "已就绪"
    }

    /// 设置页展示用：书源联网是否就绪（M2 起恒为就绪，除非启动失败）。
    var engineStatusText: String {
        engine == nil ? "不可用" : "已就绪（仅 HTTPS，单源限速，全局并发 ≤ 3）"
    }

    /// 设置页展示用：阅读与缓存服务是否就绪。
    var readerStatusText: String {
        contentService == nil || libraryService == nil ? "不可用" : "已就绪（缓存优先、自动预取下一章、LRU 上限可调）"
    }

    /// 设置页展示用：听书服务是否就绪。
    var ttsStatusText: String {
        tts.isAvailable ? "已就绪（系统语音、后台音频、锁屏控制、定时停止）" : "不可用"
    }
}
