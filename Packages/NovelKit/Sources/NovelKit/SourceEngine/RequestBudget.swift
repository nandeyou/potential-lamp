import Foundation

/// 单次书源测试的 HTTP 请求预算（设计方案 3.7：测试最多 4 次请求，含重试的每一次尝试）。
///
/// 线程安全；`consume()` 在超限时抛 `RequestBudgetExceeded`，由 `BookSourceEngine` 的 `HTTPAttemptGate` 传给 `HTTPClient.fetch`，
/// 该错误不是 `AppError`，不会被重试。
public final class RequestBudget: @unchecked Sendable {

    public let limit: Int
    private let lock = NSLock()
    private var used = 0

    public init(limit: Int) {
        self.limit = max(0, limit)
    }

    /// 已消耗的请求次数。
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return used
    }

    /// 剩余可用次数。
    public var remaining: Int {
        lock.lock()
        defer { lock.unlock() }
        return max(0, limit - used)
    }

    /// 消耗一次请求名额；超限时抛 `RequestBudgetExceeded`。
    public func consume() throws {
        lock.lock()
        defer { lock.unlock() }
        guard used < limit else {
            throw RequestBudgetExceeded(limit: limit)
        }
        used += 1
    }
}

/// 测试请求预算耗尽（设计方案 3.7：测试书源最多 4 次请求）。
public struct RequestBudgetExceeded: Error, Equatable, Sendable {

    public let limit: Int

    public init(limit: Int) {
        self.limit = limit
    }
}
