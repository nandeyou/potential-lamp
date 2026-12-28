import Foundation

/// 请求限速与全局并发控制（设计方案 3.7 / 5.4）。
///
/// - **单源限速**：`withSlot` 在真正开始操作前通过 `waitForSourceTurn` 循环检查当前时刻是否已到该源的下一个可用时刻：
///   未到则睡眠到该时刻后重新检查；到了才把 `nextAvailable` 推进 `minIntervalMs` 并立即开始。
///   因为“检查 + 占用时刻”在 actor 内是不可分割的，即使某个调用在等待后被系统延迟调度，
///   它也只能把后续同名请求继续往后推，不会出现两个同源请求挤在同一时刻放行。
/// - **全局并发**：同一时刻在途请求数不超过 `maximumConcurrentRequests`（默认 3）。名额用 FIFO 等待队列移交，释放时直接唤起下一个等待者。
/// - **可注入时钟与睡眠**：单测用假时钟 + 注入睡眠断言等待序列（不真实等待），或用真实时钟 + 时间戳断言同源请求间隔 ≥ `minIntervalMs`。
public actor RequestScheduler {

    public typealias Clock = @Sendable () -> TimeInterval
    public typealias Sleeper = @Sendable (_ nanoseconds: UInt64) async throws -> Void

    /// 全局最大在途请求数（设计方案 SE-02：全局并发 ≤ 3）。
    public let maximumConcurrentRequests: Int

    private let clock: Clock
    private let sleeper: Sleeper
    /// 测试观察钩子：每当一次调用占用了某源的开始时刻（`now`），在 actor 内同步回调 `(sourceID, now)`。
    private let onSourceTurnClaimed: (@Sendable (_ sourceID: String, _ now: TimeInterval) -> Void)?
    /// 每个书源的下一次可用时间（秒，时钟同源）。
    private var nextAvailable: [String: TimeInterval] = [:]
    /// 已占用（含已移交给等待者）的全局名额数。
    private var inFlight = 0
    /// 等待全局名额的 FIFO 队列。
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        maximumConcurrentRequests: Int = 3,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: $0) },
        onSourceTurnClaimed: (@Sendable (_ sourceID: String, _ now: TimeInterval) -> Void)? = nil
    ) {
        self.maximumConcurrentRequests = max(1, maximumConcurrentRequests)
        self.clock = clock
        self.sleeper = sleeper
        self.onSourceTurnClaimed = onSourceTurnClaimed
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
    /// 顺序：等到该源的下一个可用时刻并占用它（循环检查，见 `waitForSourceTurn`）→ 获取全局名额（FIFO）→ 执行 `operation` → 释放名额。
    /// `operation` 抛错时同样释放名额；等待期间被取消时直接抛出且不占用全局名额。
    public func withSlot<T: Sendable>(
        sourceID: String,
        minIntervalMs: Int,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await waitForSourceTurn(sourceID: sourceID, minIntervalMs: minIntervalMs)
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

    /// 等到该源的上一个请求之后至少 `minIntervalMs`，然后占用此刻并把下一次可用时刻推进到 `now + interval`。
    ///
    /// 与 `reserve` 的区别：等待量不是“预约那一刻”算一次就固定，而是醒来后用真实时钟重新检查，
    /// 因此即使任务在睡眠结束后被延迟调度，实际开始时刻之间的间隔仍 ≥ `minIntervalMs`。
    /// 等待被取消时 `sleeper` 抛错直接向上传递，不占用任何时刻或名额。
    private func waitForSourceTurn(sourceID: String, minIntervalMs: Int) async throws {
        let interval = Double(max(0, minIntervalMs)) / 1000.0
        while true {
            let now = clock()
            let next = nextAvailable[sourceID] ?? now
            if now >= next {
                nextAvailable[sourceID] = now + interval
                onSourceTurnClaimed?(sourceID, now)
                return
            }
            // 向上取整到毫秒（吸收浮点误差），至少睡 1ms，避免时钟精度导致的空转。
            let waitMs = max(1, Int(((next - now) * 1000.0 - 1e-6).rounded(.up)))
            try await sleeper(UInt64(waitMs) * 1_000_000)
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
