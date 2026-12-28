import Foundation
import NovelKit

/// 应用级依赖装配：`AppPaths → AppDatabase → 各 Repository`，以及 M2 起的书源引擎（`RequestScheduler → HTTPClient → BookSourceEngine → SourceTester`）。
///
/// - 网络组件只在 M2 起创建：`HTTPClient` 默认严格 HTTPS（`allowsInsecureHTTP == false`，对应设计方案 3.7 的默认构建；
///   只有用户自有 HTTP 域名、在 Info.plist 为它加 ATS 例外并用 `ALLOW_INSECURE_HTTP_SOURCES` 重新编译时才应放开）。
/// - 不维护登录态：`HTTPClient` 使用不持久化 Cookie / 缓存的 ephemeral 会话。
/// - 打开数据库失败不会让 App 崩溃：错误写入 `startupFailure`，由 `RootView` 展示错误状态页；此时引擎相关属性全部为 nil。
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

    /// 数据库文件路径（启动失败时为 nil）。
    let databasePath: String?
    /// 打开数据库失败时的可读原因；非 nil 时根视图展示错误状态页。
    let startupFailure: String?

    init(fileManager: FileManager = .default) {
        do {
            let url = try AppPaths.databaseURL(fileManager: fileManager)
            let database = try AppDatabase.open(at: url)
            self.database = database
            self.bookSources = BookSourceRepository(writer: database.writer)
            self.books = BookRepository(writer: database.writer)
            self.chapters = ChapterRepository(writer: database.writer)
            self.cache = CacheRepository(writer: database.writer)
            self.progress = ProgressRepository(writer: database.writer)
            self.history = HistoryRepository(writer: database.writer)
            self.databasePath = url.path
            self.startupFailure = nil

            let scheduler = RequestScheduler(maximumConcurrentRequests: 3)
            let client = HTTPClient(configuration: HTTPClient.Configuration(allowsInsecureHTTP: false))
            let engine = BookSourceEngine(client: client, scheduler: scheduler)
            self.scheduler = scheduler
            self.httpClient = client
            self.engine = engine
            self.sourceTester = SourceTester(engine: engine)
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
            self.databasePath = nil
            self.startupFailure = AppError.wrapping(operation: "AppEnvironment.init", error).errorDescription
                ?? "本地数据库无法打开。"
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
}
