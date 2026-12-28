import XCTest
@testable import NovelKit

/// 语速映射与语速估算器验收（M4 / 设计方案 4.6 / 4.9）。
final class SpeechRateEstimatorTests: XCTestCase {

    // MARK: - 倍速映射（SpeechRateMapper）

    func testUtteranceRateMapping() {
        // AVSpeechUtteranceDefaultSpeechRate = 0.5，范围 0.0…1.0
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 0.5), 0.25, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 1.0), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 1.5), 0.75, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 2.0), 1.0, accuracy: 0.0001)
    }

    func testUtteranceRateClampsOutOfRangeMultipliers() {
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 0.1), 0.25, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: -3), 0.25, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: 10), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: .nan), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.utteranceRate(for: .infinity), 0.5, accuracy: 0.0001)
    }

    func testUtteranceRateIsMonotonicInMultiplier() {
        var previous: Float = -1
        for step in 0...30 {
            let multiplier = 0.5 + Double(step) * 0.05
            let rate = SpeechRateMapper.utteranceRate(for: multiplier)
            XCTAssertGreaterThanOrEqual(rate, previous)
            XCTAssertGreaterThanOrEqual(rate, SpeechRateMapper.minUtteranceRate)
            XCTAssertLessThanOrEqual(rate, SpeechRateMapper.maxUtteranceRate)
            previous = rate
        }
    }

    func testClampAndSnapMultiplier() {
        XCTAssertEqual(SpeechRateMapper.clampMultiplier(0.2), 0.5)
        XCTAssertEqual(SpeechRateMapper.clampMultiplier(9.0), 2.0)
        XCTAssertEqual(SpeechRateMapper.clampMultiplier(1.25), 1.25)
        XCTAssertEqual(SpeechRateMapper.clampMultiplier(.nan), 1.0)

        XCTAssertEqual(SpeechRateMapper.snapMultiplier(0.999), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.snapMultiplier(1.03), 1.05, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.snapMultiplier(1.02), 1.0, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.snapMultiplier(0.01), 0.5, accuracy: 0.0001)
        XCTAssertEqual(SpeechRateMapper.snapMultiplier(5.0), 2.0, accuracy: 0.0001)
        // 对齐后仍在 0.5…2.0 内且为 0.05 的整数倍
        for step in 0...30 {
            let snapped = SpeechRateMapper.snapMultiplier(0.5 + Double(step) * 0.05)
            XCTAssertEqual((snapped * 20).rounded(), snapped * 20, accuracy: 0.0001)
        }
    }

    func testMultiplierText() {
        XCTAssertEqual(SpeechRateMapper.multiplierText(1.0), "1.0x")
        XCTAssertEqual(SpeechRateMapper.multiplierText(0.5), "0.5x")
        XCTAssertEqual(SpeechRateMapper.multiplierText(1.5), "1.5x")
        XCTAssertEqual(SpeechRateMapper.multiplierText(2.0), "2.0x")
        XCTAssertEqual(SpeechRateMapper.multiplierText(0.75), "0.75x")
        XCTAssertEqual(SpeechRateMapper.multiplierText(1.25), "1.25x")
    }

    // MARK: - 估算器：默认与单调性

    func testDefaultBaselineDurations() {
        let estimator = SpeechRateEstimator()
        XCTAssertEqual(estimator.baselineUTF16PerSecond, SpeechRateEstimator.defaultUTF16PerSecond, accuracy: 0.0001)
        XCTAssertEqual(estimator.sampleCount, 0)
        XCTAssertEqual(estimator.utf16PerSecond(), 5.0, accuracy: 0.0001)

        // 100 码元：1.0x → 20s；2.0x → 10s；0.5x → 40s
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: 100), 20.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: 100, multiplier: 2.0), 10.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: 100, multiplier: 0.5), 40.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: 0, multiplier: 2.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: -10, multiplier: 2.0), 0.0, accuracy: 0.0001)
    }

    func testDurationIsMonotonicInLength() {
        let estimator = SpeechRateEstimator()
        var previous = -1.0
        for length in stride(from: 0, through: 500, by: 25) {
            let duration = estimator.estimatedDuration(utf16Length: length, multiplier: 1.3)
            XCTAssertGreaterThanOrEqual(duration, previous)
            previous = duration
        }
    }

    func testDurationDecreasesAsMultiplierIncreases() {
        let estimator = SpeechRateEstimator()
        var previous = Double.greatestFiniteMagnitude
        for step in 0...30 {
            let multiplier = 0.5 + Double(step) * 0.05
            let duration = estimator.estimatedDuration(utf16Length: 1000, multiplier: multiplier)
            XCTAssertLessThanOrEqual(duration, previous + 0.000001, "倍速越高估算时长不应变长")
            previous = duration
        }
        // 极端倍速（超出范围被夹取）与边界一致
        XCTAssertEqual(
            estimator.estimatedDuration(utf16Length: 1000, multiplier: 5.0),
            estimator.estimatedDuration(utf16Length: 1000, multiplier: 2.0),
            accuracy: 0.0001
        )
    }

    func testRateIsMonotonicInMultiplier() {
        let estimator = SpeechRateEstimator()
        var previous = 0.0
        for step in 0...30 {
            let rate = estimator.utf16PerSecond(multiplier: 0.5 + Double(step) * 0.05)
            XCTAssertGreaterThanOrEqual(rate, previous)
            XCTAssertLessThanOrEqual(rate, 20.0)
            XCTAssertGreaterThanOrEqual(rate, 1.5)
            previous = rate
        }
    }

    // MARK: - 估算器：样本与自适应

    func testFirstSampleReplacesBaseline() {
        var estimator = SpeechRateEstimator()
        estimator.record(utf16Length: 100, duration: 10, multiplier: 1.0)
        XCTAssertEqual(estimator.sampleCount, 1)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, 10.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedDuration(utf16Length: 100), 10.0, accuracy: 0.0001)
    }

    func testSampleIsNormalizedByMultiplier() {
        var estimator = SpeechRateEstimator()
        // 2.0x 下 10 秒读完 100 码元：实际 10 码元/秒，归一到 1.0x 为 5 码元/秒。
        estimator.record(utf16Length: 100, duration: 10, multiplier: 2.0)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, 5.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.utf16PerSecond(multiplier: 2.0), 10.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.utf16PerSecond(multiplier: 0.5), 2.5, accuracy: 0.0001)
    }

    func testSubsequentSamplesUseExponentialMovingAverage() {
        var estimator = SpeechRateEstimator()
        estimator.record(utf16Length: 50, duration: 10, multiplier: 1.0) // 基线 = 5
        estimator.record(utf16Length: 100, duration: 10, multiplier: 1.0) // 样本 10
        // 0.7 * 5 + 0.3 * 10 = 6.5
        XCTAssertEqual(estimator.sampleCount, 2)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, 6.5, accuracy: 0.0001)

        estimator.record(utf16Length: 65, duration: 10, multiplier: 1.0) // 样本 6.5
        XCTAssertEqual(estimator.baselineUTF16PerSecond, 6.5, accuracy: 0.0001)
        XCTAssertEqual(estimator.sampleCount, 3)
    }

    func testSamplesAreClampedToPlausibleRange() {
        var fast = SpeechRateEstimator()
        fast.record(utf16Length: 100, duration: 0.01, multiplier: 1.0)
        XCTAssertEqual(fast.baselineUTF16PerSecond, SpeechRateEstimator.plausibleRange.upperBound, accuracy: 0.0001)

        var slow = SpeechRateEstimator()
        slow.record(utf16Length: 1, duration: 100, multiplier: 1.0)
        XCTAssertEqual(slow.baselineUTF16PerSecond, SpeechRateEstimator.plausibleRange.lowerBound, accuracy: 0.0001)
    }

    func testInvalidSamplesAreIgnored() {
        var estimator = SpeechRateEstimator()
        estimator.record(utf16Length: 0, duration: 5, multiplier: 1.0)
        estimator.record(utf16Length: -10, duration: 5, multiplier: 1.0)
        estimator.record(utf16Length: 100, duration: 0, multiplier: 1.0)
        estimator.record(utf16Length: 100, duration: -1, multiplier: 1.0)
        estimator.record(utf16Length: 100, duration: .nan, multiplier: 1.0)
        estimator.record(utf16Length: 100, duration: .infinity, multiplier: 1.0)
        XCTAssertEqual(estimator.sampleCount, 0)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, SpeechRateEstimator.defaultUTF16PerSecond, accuracy: 0.0001)
    }

    func testResetRestoresDefaultBaseline() {
        var estimator = SpeechRateEstimator()
        estimator.record(utf16Length: 100, duration: 5, multiplier: 1.0)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, 20.0, accuracy: 0.0001)
        estimator.reset()
        XCTAssertEqual(estimator.sampleCount, 0)
        XCTAssertEqual(estimator.baselineUTF16PerSecond, SpeechRateEstimator.defaultUTF16PerSecond, accuracy: 0.0001)

        var custom = SpeechRateEstimator(baselineUTF16PerSecond: 1000)
        XCTAssertEqual(custom.baselineUTF16PerSecond, SpeechRateEstimator.plausibleRange.upperBound, accuracy: 0.0001)
        custom.reset(baselineUTF16PerSecond: 0)
        XCTAssertEqual(custom.baselineUTF16PerSecond, SpeechRateEstimator.defaultUTF16PerSecond, accuracy: 0.0001)
    }

    // MARK: - 已播时间与进度

    func testEstimatedElapsedAndProgress() {
        let estimator = SpeechRateEstimator(baselineUTF16PerSecond: 5.0)
        // 2.0x → 10 码元/秒；已播 50 + 10 = 60 码元 → 6 秒
        XCTAssertEqual(estimator.estimatedElapsed(completedUTF16: 50, currentUTF16: 10, multiplier: 2.0), 6.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedElapsed(completedUTF16: 0, currentUTF16: 0, multiplier: 2.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedElapsed(completedUTF16: -5, currentUTF16: -5, multiplier: 2.0), 0.0, accuracy: 0.0001)

        XCTAssertEqual(estimator.estimatedProgress(completedUTF16: 50, currentUTF16: 10, totalUTF16: 120), 0.5, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedProgress(completedUTF16: 500, currentUTF16: 0, totalUTF16: 120), 1.0, accuracy: 0.0001)
        XCTAssertEqual(estimator.estimatedProgress(completedUTF16: 10, currentUTF16: 0, totalUTF16: 0), 0.0, accuracy: 0.0001)
    }

    func testElapsedIsMonotonicWithinChapter() {
        let estimator = SpeechRateEstimator()
        var previous = -1.0
        for current in stride(from: 0, through: 200, by: 10) {
            let elapsed = estimator.estimatedElapsed(completedUTF16: 300, currentUTF16: current, multiplier: 1.25)
            XCTAssertGreaterThanOrEqual(elapsed, previous)
            previous = elapsed
        }
    }
}
