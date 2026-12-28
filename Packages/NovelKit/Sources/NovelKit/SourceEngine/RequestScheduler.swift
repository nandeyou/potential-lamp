import Foundation

/// 请求限速与全局并发控制（设计方案 3.7 / 5.4）。
///
/// - **单源限速**：`reserve(sourceID:minIntervalMs:)` 在 actor 内同步计算本次需要等待的毫秒数并推进该源的“下一次可用时间”，
///   调用方在 actor 外（或 `withSlot` 内的 sleep）等待后再发请求；因为推进发生在挂起之前，多个并发调用会依次排队，不会同时放行。
/// - **全局并发**：同一时刻在途请求数不超过 `maximumConcurrentRequests`（默认 3）。名额用 FIFO 等待队列移交，释放时直接唤起下一个等待者。
/// - **可注入时钟与睡眠**：单测用假时钟断言等待序列（不真实等待），或用真实时钟 + 时间戳断言同源请求间隔 ≥ `minIntervalMs`。
public actor RequestScheduler {

    public typealias Clock = @Sendable () -> TimeInterval
    public typealias Sleeper = @Sendable (_ nanoseconds: UInt64) async throws -> Void

    /// 全局最大在途请求数（设计方案 SE-02：全局并发 ≤ 3）。
    public let maximumConcurrentRequests: Int

    private let clock: Clock
    private let sleeper: Sleeper
    /// 每个书源的下一次可用时间（秒，时钟同源）。
    private var nextAvailable: [String: TimeInterval] = [:]
    /// 已占用（含已移交给等待者）的全局名额数。
    private var inFlight = 0
    /// 等待全局名额的 FIFO 队列。
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        maximumConcurrentRequests: Int = 3,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.maximumConcurrentRequests = max(1, maximumConcurrentRequests)
        self.clock = clock
        self.sleeper = sleeper
    }

    // MARK: - 单源限速

    /// 预留一次请求名额：返回本次需要等待的毫秒数（≥ 0），并把该源的下一次可用时间推进 `minIntervalMs`。
    ///
    /// 语义：`ready = max(now, nextAvailable[source])`；`nextAvailable[source] = ready + interval`；`wait = ready - now`。
    /// 即：空闲的源第一次请求不等待；同一源的后续请求在“上一次请求的允许发起时间 + interval”之后才能发起。
    public func reserve(sourceID: String, minIntervalMs: Int) -> Int {
        let now = clock()
        let interval = Double(max(0, minIntervalMs)) / 1000.0
        let ready = max(now, nextAvailable[sourceID] ?? now)
        nextAvailable[sourceID] = ready + interval
        let wait = max(0, ready - now)
        // 向上取整到毫秒；减去 1e-6 吸收浮点误差（例如 0.099999999 应得到 100ms 而不是 101ms）。
        return max(0, Int((wait * 1000.0 - 1e-6).rounded(.up)))
    }

    /// 当前已占用的全局名额数（测试用）。
    public var currentInFlight: Int { inFlight }

    /// 正在等待全局名额的调用数（测试用）。
    public var waitingCount: Int { waiters.count }

    // MARK: - 限速 + 全局并发

    /// 在“单源限速 + 全局并发名额”约束下执行一次请求（或任意操作）。
    ///
    /// 顺序：同步预留（推进下一次可用时间）→ 若需等待则 sleep → 获取全局名额（FIFO）→ 执行 `operation` → 释放名额。
    /// `operation` 抛错时同样释放名额；sleep 被取消时直接抛出且不占用名额（该源的下次可用时间已推进，偏保守但安全）。
    public func withSlot<T: Sendable>(
        sourceID: String,
        minIntervalMs: Int,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        let waitMs = reserve(sourceID: sourceID, minIntervalMs: minIntervalMs)
        if waitMs > 0 {
            try await sleeper(UInt64(waitMs) * 1_000_000)
        }
        await acquireSlot()
        do {
            let result = try await operation()
            releaseSlot()
            return result
        } catch {
            releaseSlot()
            throw error
        }
    }

    // MARK: - 全局并发名额

    private func acquireSlot() async {
        if inFlight < maximumConcurrentRequests {
            inFlight += 1
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
        // 名额由 releaseSlot() 直接移交（inFlight 保持不变），这里拿到即可继续执行。
    }

    private func releaseSlot() {
        if waiters.isEmpty {
            inFlight = max(0, inFlight - 1)
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}
