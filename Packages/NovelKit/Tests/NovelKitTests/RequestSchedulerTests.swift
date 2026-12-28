import XCTest
@testable import NovelKit

/// 限速与全局并发调度验收（设计方案 3.7 / 5.4 / M2 验收：同源 5 并发间隔 ≥ minIntervalMs、全局并发 ≤ 3）。
final class RequestSchedulerTests: XCTestCase {

    // MARK: - 测试辅助

    /// 可手动推进的假时钟（秒）。
    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval

        init(_ value: TimeInterval) {
            self.value = value
        }

        var now: TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func advance(_ delta: TimeInterval) {
            lock.lock()
            value += delta
            lock.unlock()
        }
    }

    /// 线程安全的数值记录器（用于在并发闭包里收集数据）。
    private final class Recorder<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Value] = []

        func append(_ value: Value) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        func snapshot() -> [Value] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// 线程安全的并发探针：记录当前在途数、历史最大值与完成数。
    private final class ConcurrencyProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var current = 0
        private var maximum = 0
        private var completed = 0

        func enter() {
            lock.lock()
            current += 1
            maximum = max(maximum, current)
            lock.unlock()
        }

        func leave() {
            lock.lock()
            current -= 1
            completed += 1
            lock.unlock()
        }

        func snapshot() -> (maximum: Int, completed: Int, current: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (maximum, completed, current)
        }
    }

    // MARK: - reserve：注入时钟的纯逻辑断言

    func testReserveSequenceWithInjectedClock() async {
        let clock = FakeClock(100)
        let scheduler = RequestScheduler(clock: { clock.now })

        // 第一次：不等待，并把下一次可用时间推进到 100.5
        let first = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(first, 0)
        // 第二次：同一源仍需等待 500ms
        let second = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(second, 500)
        // 第三次：再排 500ms（累计到 101.0）
        let third = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(third, 1000)

        // 另一个源互不影响
        let otherSource = await scheduler.reserve(sourceID: "b", minIntervalMs: 500)
        XCTAssertEqual(otherSource, 0)

        // 时钟前进 0.7s：a 的下一次可用时间为 101.5，剩余等待 100.8 → 800ms
        clock.advance(0.7)
        let fourth = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(fourth, 800)

        // 时钟前进 10s（远超排期）：不再等待，只从当前时间重新排期
        clock.advance(10)
        let fifth = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(fifth, 0)

        // 上一行把 a 的下一次可用时间设为 now + 0.5；时钟再走 0.2s 后剩余 300ms
        clock.advance(0.2)
        let sixth = await scheduler.reserve(sourceID: "a", minIntervalMs: 500)
        XCTAssertEqual(sixth, 300)
    }

    func testReserveTreatsNonPositiveIntervalAsNoWait() async {
        let clock = FakeClock(50)
        let scheduler = RequestScheduler(clock: { clock.now })
        for _ in 0..<3 {
            let wait = await scheduler.reserve(sourceID: "a", minIntervalMs: 0)
            XCTAssertEqual(wait, 0)
        }
        let negative = await scheduler.reserve(sourceID: "a", minIntervalMs: -100)
        XCTAssertEqual(negative, 0)
    }

    func testReserveRoundsSubMillisecondWaitUp() async {
        let clock = FakeClock(10.0004)
        let scheduler = RequestScheduler(clock: { clock.now })
        // 排期到 10.0004 + 0.1 = 10.1004，下一次等待 100ms
        _ = await scheduler.reserve(sourceID: "a", minIntervalMs: 100)
        let wait = await scheduler.reserve(sourceID: "a", minIntervalMs: 100)
        XCTAssertEqual(wait, 100)

        // 亚毫秒余数向上取整，不会提前放行
        clock.advance(0.05)
        let fractional = await scheduler.reserve(sourceID: "b", minIntervalMs: 1)
        XCTAssertEqual(fractional, 0)
        let fractionalSecond = await scheduler.reserve(sourceID: "b", minIntervalMs: 1)
        XCTAssertEqual(fractionalSecond, 1)
    }

    // MARK: - withSlot：注入时钟 + 注入睡眠

    func testWithSlotUsesInjectedClockAndSleeperWithoutRealWaiting() async {
        let clock = FakeClock(0)
        let sleeps = Recorder<UInt64>()
        let starts = Recorder<TimeInterval>()
        // 注入的睡眠不真实等待，只把假时钟推进相应的秒数：等待期间时钟从未前进的调用不会空转。
        let scheduler = RequestScheduler(
            clock: { clock.now },
            sleeper: { nanoseconds in
                sleeps.append(nanoseconds)
                clock.advance(Double(nanoseconds) / 1_000_000_000)
            }
        )

        // 5 个并发调用同一源（间隔 250ms）：第 1 个不等待，其余在虚拟时间里依次排到 250/500/750/1000ms
        var results: [Int] = []
        await withTaskGroup(of: Int?.self) { group in
            for index in 0..<5 {
                group.addTask {
                    try? await scheduler.withSlot(sourceID: "same", minIntervalMs: 250) {
                        starts.append(clock.now)
                        return index
                    }
                }
            }
            for await value in group {
                if let value {
                    results.append(value)
                }
            }
        }

        XCTAssertEqual(results.sorted(), [0, 1, 2, 3, 4])
        // 至少发生 4 次等待，且每次等待都是毫秒级的正整数
        let waited = sleeps.snapshot()
        XCTAssertGreaterThanOrEqual(waited.count, 4)
        XCTAssertTrue(waited.allSatisfy { $0 > 0 && $0 % 1_000 == 0 }, "\(waited)")

        // 核心不变量：实际开始时刻（虚拟时钟）两两间隔 ≥ 250ms，总跨度 ≥ 1s
        let startTimes = starts.snapshot().sorted()
        XCTAssertEqual(startTimes.count, 5)
        for index in 1..<startTimes.count {
            let gap = startTimes[index] - startTimes[index - 1]
            XCTAssertGreaterThanOrEqual(gap, 0.25 - 1e-9, "第 \(index) 次与第 \(index - 1) 次开始间隔 \(gap)s，应 ≥ 0.25s")
        }
        XCTAssertGreaterThanOrEqual(startTimes[4] - startTimes[0], 1.0 - 1e-9)

        let inFlight = await scheduler.currentInFlight
        let waiting = await scheduler.waitingCount
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(waiting, 0)
    }

    // MARK: - 并发下的同源间隔 ≥ minIntervalMs（虚拟时钟：不受 CI 负载抖动影响）

    /// 用注入的虚拟时钟驱动真实的并发路径：每个任务醒来时推进虚拟时钟，操作开始瞬间记录虚拟时刻。
    /// 相比墙钟更稳定：不会因为 runner 卡顿让“开始记录”本身被延迟而误报；且检验的正是调度器的真实保证
    /// （上一请求占用时刻 + interval 之前，同源下一次操作不会开始）。
    func testFiveConcurrentRequestsToSameSourceAreSpacedByMinInterval() async {
        let clock = FakeClock(1_000)
        let base: TimeInterval = 1_000
        let minIntervalMs = 80
        let claims = Recorder<TimeInterval>()
        let results = Recorder<Int>()
        let failures = Recorder<String>()

        let scheduler = RequestScheduler(
            maximumConcurrentRequests: 3,
            clock: { clock.now },
            sleeper: { nanoseconds in
                // 虚拟时间推进到本次睡眠结束；两个等待者重叠时时钟可能略微多走，但不会倒退。
                clock.advance(Double(nanoseconds) / 1_000_000_000)
            },
            onSourceTurnClaimed: { _, now in
                // 在 actor 内同步回调：记录的是“占用开始时刻”本身，而不是操作被调度执行的时刻，避免 runner 抖动干扰。
                claims.append(now - base)
            }
        )

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                group.addTask {
                    do {
                        let value = try await scheduler.withSlot(sourceID: "source-same", minIntervalMs: minIntervalMs) { index }
                        results.append(value)
                    } catch {
                        failures.append("\(error)")
                    }
                }
            }
            await group.waitForAll()
        }

        XCTAssertTrue(failures.snapshot().isEmpty, "不应有失败：\(failures.snapshot())")
        XCTAssertEqual(results.snapshot().sorted(), [0, 1, 2, 3, 4])
        let times = claims.snapshot().sorted()
        XCTAssertEqual(times.count, 5)
        // 不变量：任意相邻两次占用开始时刻的间隔 ≥ minInterval（80ms）
        let tolerance = 1e-6
        for index in 1..<times.count {
            let gap = times[index] - times[index - 1]
            XCTAssertGreaterThanOrEqual(
                gap,
                Double(minIntervalMs) / 1000.0 - tolerance,
                "同源第 \(index) 次与第 \(index - 1) 次请求间隔 \(gap * 1000)ms，应 ≥ \(minIntervalMs)ms"
            )
        }
        // 总跨度至少 4 × 80ms = 320ms
        XCTAssertGreaterThanOrEqual(times[4] - times[0], 4 * Double(minIntervalMs) / 1000.0 - tolerance)

        let inFlight = await scheduler.currentInFlight
        let waiting = await scheduler.waitingCount
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(waiting, 0)
    }

    // MARK: - 全局并发 ≤ 3

    func testGlobalConcurrencyNeverExceedsMaximum() async {
        let scheduler = RequestScheduler(maximumConcurrentRequests: 3)
        let probe = ConcurrencyProbe()
        let failures = Recorder<String>()

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<9 {
                group.addTask {
                    do {
                        _ = try await scheduler.withSlot(sourceID: "source-\(index)", minIntervalMs: 0) {
                            probe.enter()
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            probe.leave()
                            return 0
                        }
                    } catch {
                        failures.append("\(error)")
                    }
                }
            }
            await group.waitForAll()
        }

        XCTAssertTrue(failures.snapshot().isEmpty, "不应有失败：\(failures.snapshot())")
        let snapshot = probe.snapshot()
        XCTAssertLessThanOrEqual(snapshot.maximum, 3, "全局在途请求不应超过 3，实际达到 \(snapshot.maximum)")
        XCTAssertGreaterThanOrEqual(snapshot.maximum, 2, "不同源的请求应能并行执行")
        XCTAssertEqual(snapshot.completed, 9)
        XCTAssertEqual(snapshot.current, 0)
        let inFlight = await scheduler.currentInFlight
        let waiting = await scheduler.waitingCount
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(waiting, 0)
    }

    // MARK: - 异常路径不泄漏名额

    func testSlotIsReleasedWhenOperationThrows() async {
        struct Boom: Error {}
        let scheduler = RequestScheduler(maximumConcurrentRequests: 2)

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                group.addTask {
                    do {
                        _ = try await scheduler.withSlot(sourceID: "s-\(index)", minIntervalMs: 0) {
                            try await Task.sleep(nanoseconds: 10_000_000)
                            throw Boom()
                        }
                        XCTFail("应当抛错")
                    } catch is Boom {
                        // 预期
                    } catch {
                        XCTFail("意外错误：\(error)")
                    }
                }
            }
            await group.waitForAll()
        }

        let inFlight = await scheduler.currentInFlight
        let waiting = await scheduler.waitingCount
        XCTAssertEqual(inFlight, 0)
        XCTAssertEqual(waiting, 0)

        // 名额已归还：后续请求仍可执行
        let value = try? await scheduler.withSlot(sourceID: "after", minIntervalMs: 0) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testCancelledWaitDoesNotOccupySlot() async {
        let scheduler = RequestScheduler(maximumConcurrentRequests: 3)

        // 先把源 x 的下一次可用时间推到 1 秒后
        let first = try? await scheduler.withSlot(sourceID: "x", minIntervalMs: 1000) { 1 }
        XCTAssertEqual(first, 1)

        // 第二个调用需要等待约 1 秒，期间取消
        let task = Task { () -> Int in
            try await scheduler.withSlot(sourceID: "x", minIntervalMs: 1000) { 2 }
        }
        try? await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        let result = await task.result
        switch result {
        case .success:
            XCTFail("被取消的等待不应成功执行")
        case .failure:
            break
        }

        let inFlight = await scheduler.currentInFlight
        XCTAssertEqual(inFlight, 0)
        let waiting = await scheduler.waitingCount
        XCTAssertEqual(waiting, 0)

        // 其它源不受影响
        let other = try? await scheduler.withSlot(sourceID: "y", minIntervalMs: 0) { 3 }
        XCTAssertEqual(other, 3)
    }
}
