import Foundation
import UIKit
import CryptoKit
import NovelKit

/// 本地封面缓存（设计方案 2.1 / DE-03 / SH-03）：封面只缓存在 `Application Support/NovelReader/Covers/`，
/// 只存文件名到 `book.cover_path`，不进 iCloud 备份；删除书时由应用层清理对应文件。
///
/// - 只接受 HTTPS 地址（默认构建不允许明文 HTTP），响应必须是图片、≤ 5 MB；
/// - 不保存 Cookie / 缓存会话为 ephemeral；
/// - 下载失败返回 nil，界面使用占位图，不影响加入书架与阅读。
final class CoverStore: @unchecked Sendable {

    static let maxCoverBytes = 5 * 1024 * 1024

    private let directory: URL?

    init(fileManager: FileManager = .default) {
        if let base = try? AppPaths.prepareApplicationSupportDirectory(fileManager: fileManager) {
            let dir = base.appendingPathComponent(AppPaths.coversFolderName, isDirectory: true)
            if !fileManager.fileExists(atPath: dir.path) {
                try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dir
            try? mutable.setResourceValues(values)
            self.directory = dir
        } else {
            self.directory = nil
        }
    }

    /// 本地文件 URL（拒绝带路径分隔符 / `..` 的文件名）。
    func fileURL(fileName: String) -> URL? {
        guard let directory, !fileName.isEmpty, !fileName.contains("/"), !fileName.contains("\\"), !fileName.contains("..") else {
            return nil
        }
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }

    func hasCover(fileName: String) -> Bool {
        guard let url = fileURL(fileName: fileName) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func loadImage(fileName: String) -> UIImage? {
        guard let url = fileURL(fileName: fileName), let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    @discardableResult
    func remove(fileName: String?) -> Bool {
        guard let fileName, let url = fileURL(fileName: fileName) else { return false }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// 下载封面并写入本地缓存，返回本地文件名；任何失败（非 HTTPS、非 2xx、非图片、超过 5 MB、解码失败）返回 nil。
    func download(from remoteURL: URL) async -> String? {
        guard let directory else { return nil }
        guard remoteURL.scheme?.lowercased() == "https", remoteURL.host != nil else { return nil }
        var request = URLRequest(url: remoteURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            if let mime = http.mimeType?.lowercased(), !mime.hasPrefix("image/") { return nil }
            guard data.count <= Self.maxCoverBytes else { return nil }
            guard UIImage(data: data) != nil else { return nil }
            let name = Self.fileName(for: remoteURL)
            let target = directory.appendingPathComponent(name, isDirectory: false)
            try data.write(to: target, options: [.atomic])
            return name
        } catch {
            return nil
        }
    }

    /// 以封面地址的 SHA-256 作为本地文件名。
    static func fileName(for remoteURL: URL) -> String {
        let digest = SHA256.hash(data: Data(remoteURL.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".img"
    }
}
