import Foundation
import NovelKit

/// 应用级依赖装配：`AppPaths → AppDatabase → 各 Repository`。
///
/// - M1 阶段不包含任何网络组件：不创建 `URLSession`、不发起请求（设计方案 M1 验收第 8 条）。
/// - 打开数据库失败不会让 App 崩溃：错误写入 `startupFailure`，由 `RootView` 展示错误状态页。
/// - 本地 SQLite 的单次读写都是毫秒级；M1 的界面操作直接在调用处同步访问，重活（网络/解析/批量写入）
///   在 M2 之后移到后台，不在主线程执行。
final class AppEnvironment: ObservableObject {

    let database: AppDatabase?
    let bookSources: BookSourceRepository?
    let books: BookRepository?
    let chapters: ChapterRepository?
    let cache: CacheRepository?
    let progress: ProgressRepository?
    let history: HistoryRepository?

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
        } catch {
            self.database = nil
            self.bookSources = nil
            self.books = nil
            self.chapters = nil
            self.cache = nil
            self.progress = nil
            self.history = nil
            self.databasePath = nil
            self.startupFailure = AppError.wrapping(operation: "AppEnvironment.init", error).errorDescription
                ?? "本地数据库无法打开。"
        }
    }

    /// 设置页展示用：数据库是否就绪。
    var storeStatusText: String {
        database == nil ? "不可用" : "已就绪"
    }
}
