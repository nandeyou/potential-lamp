import Foundation

/// 听书定时停止（设计方案 4.8）：以壁钟截止时间计时的单个 Task；不跨进程恢复。
///
/// - `start(minutes:)` 会替换旧计时；`cancel()` 清除计时；
/// - 到点后清除截止时间并回调 `onFire`（只回调一次）；
/// - `onTick` 在剩余秒数变化时回调（nil 表示未计时），供播放器显示“剩余 mm:ss”。
@MainActor
final class SleepTimer: ObservableObject {

    /// 截止时间（壁钟）；nil 表示未计时。
    @Published private(set) var deadline: Date?
    /// 剩余秒数（向上取整）；未计时为 nil。
    @Published private(set) var remainingSeconds: Int?

    var onFire: (() -> Void)?
    var onTick: ((Int?) -> Void)?

    private let nowProvider: () -> Date
    private let tickNanoseconds: UInt64
    private var task: Task<Void, Never>?

    init(now: @escaping () -> Date = { Date() }, tickNanoseconds: UInt64 = 500_000_000) {
        self.nowProvider = now
        self.tickNanoseconds = tickNanoseconds
    }

    var isActive: Bool { deadline != nil }

    /// 以当前时间为起点启动（或替换）计时。
    func start(minutes: Int) {
        cancel()
        guard minutes > 0 else { return }
        let target = nowProvider().addingTimeInterval(Double(minutes) * 60)
        deadline = target
        publishRemaining()
        let interval = tickNanoseconds
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                if Task.isCancelled { return }
                guard let self else { return }
                if self.tick() { return }
            }
        }
    }

    /// 取消计时（不回调 onFire）。
    func cancel() {
        task?.cancel()
        task = nil
        guard deadline != nil else { return }
        deadline = nil
        remainingSeconds = nil
        onTick?(nil)
    }

    /// 返回 true 表示已到点并结束计时。
    private func tick() -> Bool {
        guard let deadline else { return true }
        let remaining = deadline.timeIntervalSince(nowProvider())
        if remaining <= 0 {
            task = nil
            self.deadline = nil
            remainingSeconds = nil
            onTick?(nil)
            onFire?()
            return true
        }
        publishRemaining()
        return false
    }

    private func publishRemaining() {
        guard let deadline else { return }
        let remaining = deadline.timeIntervalSince(nowProvider())
        let seconds = max(1, Int(remaining.rounded(.up)))
        if remainingSeconds != seconds {
            remainingSeconds = seconds
            onTick?(seconds)
        }
    }

    /// 剩余时间文案：`mm:ss`（未计时返回 nil）。
    static func remainingText(_ seconds: Int?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        let minutes = seconds / 60
        let rest = seconds % 60
        return String(format: "%02d:%02d", minutes, rest)
    }
}
