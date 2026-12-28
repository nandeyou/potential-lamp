import Foundation
import GRDB

/// 存储层失败的归类（`AppError.storage` 的载荷）。
public struct StorageFailure: Error, Equatable, Sendable {

    public enum Kind: String, Equatable, Sendable {
        /// 约束冲突：主键/唯一、外键、CHECK、NOT NULL 等（SQLITE_CONSTRAINT）。
        case constraint
        /// 数据库被占用或锁定（SQLITE_BUSY / SQLITE_LOCKED），通常是短暂并发。
        case busyOrLocked
        /// 磁盘已满（SQLITE_FULL）。
        case diskFull
        /// 数据库文件损坏或不是合法数据库（SQLITE_CORRUPT / SQLITE_NOTADB）。
        case corrupt
        /// 其他存储错误。
        case other
    }

    public var kind: Kind
    /// 触发失败的仓储操作，如 "BookRepository.add"；只用于日志与排查，不直接展示给用户。
    public var operation: String
    /// 底层错误描述（GRDB/SQLite message，不含用户正文）。
    public var message: String

    public init(kind: Kind, operation: String, message: String) {
        self.kind = kind
        self.operation = operation
        self.message = message
    }
}

/// 统一错误分类（设计方案 5.4 / 4.10）。
///
/// M1 只落地本地校验与存储两类；网络（超时 / ATS / HTTP 状态 / 解码）、解析、空内容、
/// 访问受限、不支持引擎、TTS 等分类在 M2 / M4 按需扩展，扩展时只新增 case，不改已有 case 语义。
///
/// `pointer` 约定：
/// - 对 JSON 文档使用 RFC 6901 JSON Pointer（根为 ""，如 "/rules/search/name"）；
/// - 对结构化入参使用字段路径（如 "chapters[2].index"、"charCount"）。
public enum AppError: Error, Equatable, Sendable {

    /// 输入或书源文档校验失败；被拒的写入不产生任何数据库变更。
    case validation(pointer: String, message: String)
    /// 目标记录不存在（更新、状态变更时）；`entity` 为数据库表名（如 "book_source"）。
    case notFound(entity: String, id: String)
    /// 存储层失败；数据库事务已回滚。
    case storage(StorageFailure)
    /// 网络请求失败（超时 / 离线 / ATS 拦截 / HTTP 状态码 / 响应过大 / 取消等）。M2 起使用。
    case network(NetworkFailure)
    /// 响应字节无法按书源 `charset` 解码，或解码后替换字符（U+FFFD）比例过高。M2 起使用。
    case decoding(String)
    /// HTML / JSON 解析失败、选择器无效、URL 结果非法等。M2 起使用。
    case parsing(String)
    /// 正文有效字符不足 20 或为空（不写缓存）。M2 起使用。
    case emptyContent(String)
    /// 页面命中登录 / 验证码 / 付费等访问受限特征（只提示原因，不做任何绕过）。M2 起使用。
    case accessRestricted(String)
    /// 规则需要当前构建未启用的引擎（如 `xpath`）。M2 起使用。
    case unsupportedEngine(String)
    /// 书已加入书架，但所属书源已被删除（`book.source_id` 为 NULL 或查不到书源），且本章没有缓存。
    /// 按设计方案 SH-04：已缓存章节仍可读，未缓存章节给出该错误，不做任何绕过或自动重挂。M3 起使用。
    case sourceMissing(String)

    /// 把任意底层错误包装为 `AppError`：已经是 `AppError` 的原样返回；`DatabaseError` 按 SQLite 主结果码归类。
    public static func wrapping(operation: String, _ error: Error) -> AppError {
        if let appError = error as? AppError {
            return appError
        }
        if let dbError = error as? DatabaseError {
            // SQLite 主结果码（resultCode 已取 extendedResultCode 的低 8 位）：
            // 19 = SQLITE_CONSTRAINT、5 = SQLITE_BUSY、6 = SQLITE_LOCKED、13 = SQLITE_FULL、11 = SQLITE_CORRUPT、26 = SQLITE_NOTADB。
            let primary = dbError.resultCode.rawValue
            let kind: StorageFailure.Kind
            switch primary {
            case 19:
                kind = .constraint
            case 5, 6:
                kind = .busyOrLocked
            case 13:
                kind = .diskFull
            case 11, 26:
                kind = .corrupt
            default:
                kind = .other
            }
            let message = dbError.message ?? "SQLite result code \(primary)"
            return .storage(StorageFailure(kind: kind, operation: operation, message: message))
        }
        return .storage(StorageFailure(kind: .other, operation: operation, message: String(describing: error)))
    }
}

extension AppError: LocalizedError {

    /// 面向用户的简短文案；UI 可在此基础上按分类补充重试/排查建议。
    public var errorDescription: String? {
        switch self {
        case let .validation(pointer, message):
            return pointer.isEmpty ? message : "\(message)（位置：\(pointer)）"
        case let .notFound(entity, id):
            return "未找到 \(entity)（id：\(id)）"
        case let .storage(failure):
            switch failure.kind {
            case .constraint:
                return "数据约束冲突，保存失败，未写入任何变更。"
            case .busyOrLocked:
                return "数据库正忙，请稍后重试。"
            case .diskFull:
                return "设备存储空间不足，保存失败。"
            case .corrupt:
                return "本地数据库文件异常，请先导出书源并保留原文件排查。"
            case .other:
                return "本地数据读写失败。"
            }
        case let .network(failure):
            switch failure.kind {
            case .offline:
                return "网络不可用，请检查连接后重试。"
            case .timeout:
                return "请求超时，请稍后重试。"
            case .atsBlocked:
                return "当前构建仅支持 HTTPS，系统已拦截不安全的 HTTP 请求。"
            case let .httpStatus(code):
                switch code {
                case 401, 403:
                    return "访问受限（HTTP \(code)）：需要登录或无权访问，本应用不做任何绕过。"
                case 404:
                    return "页面不存在（HTTP 404）。"
                case 429:
                    return "请求过于频繁（HTTP 429），请稍后重试。"
                case 500...599:
                    return "服务器错误（HTTP \(code)），请稍后重试。"
                default:
                    return "请求失败（HTTP \(code)）。"
                }
            case let .responseTooLarge(limit):
                return "响应内容过大（超过 \(limit) 字节），已停止解析。"
            case .cancelled:
                return "请求已取消。"
            case .other:
                return "网络请求失败：\(failure.message)"
            }
        case let .decoding(message):
            return "响应内容无法解码：\(message)"
        case let .parsing(message):
            return "解析失败：\(message)"
        case let .emptyContent(message):
            return "正文为空或有效内容过少：\(message)"
        case let .accessRestricted(message):
            return "访问受限：\(message)"
        case let .unsupportedEngine(engine):
            return "规则需要 \(engine) 引擎，当前构建未启用（可保存，但无法执行）。"
        case let .sourceMissing(message):
            return "书源缺失：\(message)"
        }
    }
}

/// 网络失败分类（`AppError.network` 的载荷）。
public struct NetworkFailure: Error, Equatable, Sendable {

    public enum Kind: Equatable, Sendable {
        /// 设备离线 / 无法连接主机。
        case offline
        /// 请求超时。
        case timeout
        /// App Transport Security 拦截了非 HTTPS 请求。
        case atsBlocked
        /// 非 2xx 的 HTTP 状态码。
        case httpStatus(Int)
        /// 响应体超过上限（字节数）。
        case responseTooLarge(Int)
        /// 任务被取消（例如退出页面）。
        case cancelled
        /// 其它 URLSession 错误。
        case other
    }

    public var kind: Kind
    /// 出错的 URL（仅用于展示/日志，不含敏感 query 时才记录）。
    public var url: String?
    public var message: String

    public init(kind: Kind, url: String? = nil, message: String) {
        self.kind = kind
        self.url = url
        self.message = message
    }
}

/// 错误摘要类文本列的截断工具：避免把长正文或敏感头写进 `last_error`（设计方案 2.3 的 500 字符以内的摘要约定）。
enum SummaryText {

    /// 摘要长度上限（按字符计）。
    static let limit = 500

    static func truncated(_ text: String?, limit: Int = SummaryText.limit) -> String? {
        guard let text else { return nil }
        return text.count <= limit ? text : String(text.prefix(limit))
    }
}
