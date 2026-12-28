import Foundation
import GRDB

/// 数据库装配与打开（设计方案 2.1 / 2.6）。
///
/// - App 使用 `DatabasePool`（WAL）：读多写少，听书进度写与正文读可并行。
/// - 连接参数：`foreign_keys = ON`、`busyMode = .timeout(5)`、WAL、`synchronous = NORMAL`。
/// - 所有打开路径都会自动执行未完成的迁移（当前只有 `v1_initial`）。
public struct AppDatabase: @unchecked Sendable {

    /// 写连接（同时可读）。Repository 一律通过它访问数据库。
    public let writer: any DatabaseWriter

    /// 读连接视图；需要只读查询时使用。
    public var reader: any DatabaseReader { writer }

    /// 用已有的 writer/queue 装配并迁移。测试用 `DatabaseQueue`，App 用 `DatabasePool`。
    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try NovelReaderMigrations.migrator.migrate(writer)
    }

    /// 打开（或创建）指定路径的 SQLite 文件。父目录需已存在（见 `AppPaths`）。
    public static func open(at url: URL) throws -> AppDatabase {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(5)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        return try AppDatabase(writer: pool)
    }

    /// 仅用于测试：内存库（`DatabaseQueue`，单连接）。
    public static func inMemory() throws -> AppDatabase {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let queue = try DatabaseQueue(configuration: configuration)
        return try AppDatabase(writer: queue)
    }

    /// 关闭连接（测试/退出时使用；App 进程退出时由系统回收）。
    public func close() throws {
        try writer.close()
    }

    /// `PRAGMA quick_check`：全部返回 `"ok"` 时为 true（设计方案 2.6）。
    public func quickCheck() throws -> Bool {
        try writer.read { db in
            let result = try String.fetchOne(db, sql: "PRAGMA quick_check") ?? ""
            return result.lowercased() == "ok"
        }
    }
}
