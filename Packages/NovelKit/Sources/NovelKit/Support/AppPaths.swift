import Foundation

/// 本地文件路径与保护属性（设计方案 2.1）。
///
/// - 数据库：`Application Support/NovelReader/novelreader.sqlite`（含 `-wal` / `-shm`）。
/// - 目录与文件保护等级 `.completeUntilFirstUserAuthentication`，保证锁屏后台朗读时仍可读下一章；
///   目录设置 `isExcludedFromBackup = true`，不进 iCloud 备份。
/// - 模拟器不设置文件保护属性（无意义且可能报错）；真机（iOS）由 `#if os(iOS) && !targetEnvironment(simulator)` 生效。
public enum AppPaths {

    public static let appFolderName = "NovelReader"
    public static let databaseFileName = "novelreader.sqlite"
    public static let coversFolderName = "Covers"

    /// 创建并加固 `Application Support/NovelReader/`，返回其 URL。
    public static func prepareApplicationSupportDirectory(fileManager: FileManager = .default) throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent(appFolderName, isDirectory: true)
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try harden(directory, fileManager: fileManager)
        return directory
    }

    /// 默认数据库文件 URL。
    public static func databaseURL(fileManager: FileManager = .default) throws -> URL {
        let directory = try prepareApplicationSupportDirectory(fileManager: fileManager)
        return directory.appendingPathComponent(databaseFileName, isDirectory: false)
    }

    /// 对目录设置保护属性并排除出备份。新建的文件会继承目录的保护等级。
    static func harden(_ directory: URL, fileManager: FileManager) throws {
        #if os(iOS) && !targetEnvironment(simulator)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: directory.path
        )
        #endif

        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
    }
}
