import XCTest
@testable import NovelKit

/// 朗读队列、游标与定位映射验收（M4 / 设计方案 4.3 / 4.4）。
final class SpeechQueueBuilderTests: XCTestCase {

    // MARK: - 队列构建

    func testBuildEmptyParagraphsThrowsEmptyContent() {
        XCTAssertThrowsError(try SpeechQueueBuilder.build(paragraphs: [])) { error in
            guard let appError = error as? AppError, case let .emptyContent(message) = appError else {
                return XCTFail("应抛 AppError.emptyContent，实际：\(error)")
            }
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testBuildWhitespaceOnlyParagraphsThrowsEmptyContent() {
        XCTAssertThrowsError(try SpeechQueueBuilder.build(paragraphs: ["   ", "\u{3000}", "\n", "\t"])) { error in
            guard let appError = error as? AppError, case .emptyContent = appError else {
                return XCTFail("应抛 AppError.emptyContent，实际：\(error)")
            }
        }
    }

    func testBuildAssignsSequentialIDsAndParagraphIndices() throws {
        let paragraphs = ["第一段第一句。第一段第二句！", "第二段。", "第三段没有标点"]
        let segments = try SpeechQueueBuilder.build(paragraphs: paragraphs)

        XCTAssertEqual(segments.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(segments.map(\.paragraphIndex), [0, 0, 1, 2])
        XCTAssertEqual(segments.map(\.text), ["第一段第一句。", "第一段第二句！", "第二段。", "第三段没有标点"])
        // 每个片段的 text 都是对应段落的子串。
        for segment in segments {
            let ns = paragraphs[segment.paragraphIndex] as NSString
            XCTAssertEqual(ns.substring(with: segment.range), segment.text)
        }
    }

    func testBuildLongParagraphProducesMultipleSegmentsWithinLimits() throws {
        let paragraph = String(repeating: "长句，", count: 25) + String(repeating: "尾", count: 130)
        let segments = try SpeechQueueBuilder.build(paragraphs: [paragraph])

        XCTAssertGreaterThan(segments.count, 25)
        XCTAssertEqual(segments.map(\.id), Array(0..<segments.count))
        let ns = paragraph as NSString
        for segment in segments {
            XCTAssertLessThanOrEqual(segment.utf16Length, TextSegmenter.clauseLengthLimit)
            XCTAssertEqual(ns.substring(with: segment.range), segment.text)
            XCTAssertEqual(segment.paragraphIndex, 0)
        }
    }

    // MARK: - 长度统计

    func testTotalAndCompletedUTF16Length() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["一。二三。", "四五六七。"])
        // 一。=2，二三。=3，四五六七。=5
        XCTAssertEqual(segments.map(\.text), ["一。", "二三。", "四五六七。"])
        XCTAssertEqual(SpeechQueueBuilder.totalUTF16Length(of: segments), 10)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: 0), 0)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: 1), 2)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: 2), 5)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: 3), 10)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: 99), 10)
        XCTAssertEqual(SpeechQueueBuilder.completedUTF16Length(of: segments, before: -3), 0)
        XCTAssertEqual(SpeechQueueBuilder.totalUTF16Length(of: []), 0)
    }

    // MARK: - 定位 → 片段

    func testOffsetInsideSegmentMapsToThatSegment() throws {
        // 段 0："你好。世界！" → [0,3) [3,6)；段 1："再见。" → [0,3)
        let segments = try SpeechQueueBuilder.build(paragraphs: ["你好。世界！", "再见。"])
        XCTAssertEqual(segments.count, 3)

        func index(paragraph: Int, offset: Int) -> Int? {
            let locator = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: paragraph, utf16Offset: offset)
            return SpeechLocatorResolver.segmentIndex(for: locator, in: segments)
        }

        XCTAssertEqual(index(paragraph: 0, offset: 0), 0)
        XCTAssertEqual(index(paragraph: 0, offset: 2), 0)
        XCTAssertEqual(index(paragraph: 0, offset: 3), 1) // 边界归下一段
        XCTAssertEqual(index(paragraph: 0, offset: 5), 1)
        XCTAssertEqual(index(paragraph: 1, offset: 0), 2)
        XCTAssertEqual(index(paragraph: 1, offset: 2), 2)
        // 偏移为负 → 该段第一段
        XCTAssertEqual(index(paragraph: 0, offset: -5), 0)
        // 段尾之后 → 本章第一段
        XCTAssertEqual(index(paragraph: 1, offset: 3), 0)
    }

    func testGapBetweenSegmentsResolvesToNextSegment() throws {
        // 长句 "一二三，四五。"（> 60 才会按子句切）不易构造间隔，这里用硬切后 trim 形成的间隔：
        // "a" + 200 空格 + "b" → 两个片段 [0,1) 与 [201,1)。
        let paragraph = "a" + String(repeating: " ", count: 200) + "b"
        let segments = try SpeechQueueBuilder.build(paragraphs: [paragraph])
        XCTAssertEqual(segments.map(\.text), ["a", "b"])

        let inGap = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 100)
        XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: inGap, in: segments), 1)
        let atSecond = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 201)
        XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: atSecond, in: segments), 1)
    }

    func testOffsetBeyondParagraphFallsBackToNextParagraphThenFirstSegment() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["短。", "第二段。"])

        let beyondFirst = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: 0, utf16Offset: 99)
        XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: beyondFirst, in: segments), 1)

        let unknownParagraph = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: 42, utf16Offset: 0)
        XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: unknownParagraph, in: segments), 0)

        let negativeParagraph = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: -1, utf16Offset: 0)
        XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: negativeParagraph, in: segments), 0)
    }

    func testEmptySegmentsReturnNil() {
        let locator = ReadingLocator(chapterID: "c1", chapterIndex: 0, paragraphIndex: 0)
        XCTAssertNil(SpeechLocatorResolver.segmentIndex(for: locator, in: []))
        XCTAssertNil(SpeechLocatorResolver.segment(for: locator, in: []))
        XCTAssertNil(SpeechLocatorResolver.endLocator(chapterID: "c1", chapterIndex: 0, segments: []))
        XCTAssertNil(SpeechLocatorResolver.startLocator(chapterID: "c1", chapterIndex: 0, segments: []))
    }

    func testRoundTripEverySegmentStartResolvesToItself() throws {
        let paragraphs = ["第一段第一句。第一段第二句！", String(repeating: "长句，", count: 30) + "完。", "最后。"]
        let segments = try SpeechQueueBuilder.build(paragraphs: paragraphs)
        XCTAssertGreaterThan(segments.count, 30)

        for (index, segment) in segments.enumerated() {
            let locator = SpeechLocatorResolver.locator(for: segment, chapterID: "c1", chapterIndex: 4)
            XCTAssertEqual(locator.chapterID, "c1")
            XCTAssertEqual(locator.chapterIndex, 4)
            XCTAssertEqual(locator.paragraphIndex, segment.paragraphIndex)
            XCTAssertEqual(locator.utf16Offset, segment.range.location)
            XCTAssertEqual(SpeechLocatorResolver.segmentIndex(for: locator, in: segments), index)
        }
    }

    func testLocatorForSegmentClampsOffset() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["你好。世界！"])
        let second = segments[1] // range [3,3)

        let negative = SpeechLocatorResolver.locator(for: second, chapterID: "c1", chapterIndex: 2, offsetInSegment: -10)
        XCTAssertEqual(negative, ReadingLocator(chapterID: "c1", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 3))

        let middle = SpeechLocatorResolver.locator(for: second, chapterID: "c1", chapterIndex: 2, offsetInSegment: 2)
        XCTAssertEqual(middle, ReadingLocator(chapterID: "c1", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 5))

        let tooLarge = SpeechLocatorResolver.locator(for: second, chapterID: "c1", chapterIndex: 2, offsetInSegment: 99)
        XCTAssertEqual(tooLarge, ReadingLocator(chapterID: "c1", chapterIndex: 2, paragraphIndex: 0, utf16Offset: 6))
    }

    func testStartAndEndLocators() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["你好。世界！", "再见。"])
        let start = SpeechLocatorResolver.startLocator(chapterID: "c9", chapterIndex: 3, segments: segments)
        XCTAssertEqual(start, ReadingLocator(chapterID: "c9", chapterIndex: 3, paragraphIndex: 0, utf16Offset: 0))
        let end = SpeechLocatorResolver.endLocator(chapterID: "c9", chapterIndex: 3, segments: segments)
        XCTAssertEqual(end, ReadingLocator(chapterID: "c9", chapterIndex: 3, paragraphIndex: 1, utf16Offset: 3))
    }

    // MARK: - 队列游标

    func testCursorAdvancesAndFinishes() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["一。二。", "三。"])
        var cursor = SpeechQueueCursor(segments: segments)

        XCTAssertFalse(cursor.isFinished)
        XCTAssertEqual(cursor.current?.id, 0)
        XCTAssertTrue(cursor.hasNext)
        XCTAssertEqual(cursor.completedUTF16Length, 0)
        XCTAssertEqual(cursor.totalUTF16Length, 6)

        XCTAssertEqual(cursor.advance()?.id, 1)
        XCTAssertEqual(cursor.completedUTF16Length, 2)
        XCTAssertEqual(cursor.advance()?.id, 2)
        XCTAssertEqual(cursor.completedUTF16Length, 4)
        XCTAssertFalse(cursor.hasNext)
        XCTAssertNil(cursor.advance())
        XCTAssertTrue(cursor.isFinished)
        XCTAssertNil(cursor.current)
        XCTAssertNil(cursor.advance(), "完成后继续推进仍返回 nil")
        XCTAssertTrue(cursor.isFinished)

        cursor.restart()
        XCTAssertFalse(cursor.isFinished)
        XCTAssertEqual(cursor.current?.id, 0)
    }

    func testCursorJumpClampsAndClearsFinished() throws {
        let segments = try SpeechQueueBuilder.build(paragraphs: ["一。二。三。"])
        var cursor = SpeechQueueCursor(segments: segments, startIndex: 99)
        XCTAssertEqual(cursor.currentIndex, 2)
        XCTAssertEqual(cursor.current?.id, 2)

        cursor.jump(to: -5)
        XCTAssertEqual(cursor.currentIndex, 0)
        XCTAssertEqual(cursor.current?.id, 0)

        cursor.jump(to: 1)
        XCTAssertEqual(cursor.current?.id, 1)

        cursor.advance()
        cursor.advance()
        XCTAssertTrue(cursor.isFinished)
        cursor.jump(to: 0)
        XCTAssertFalse(cursor.isFinished)
        XCTAssertEqual(cursor.current?.id, 0)
    }

    func testCursorWithEmptySegmentsIsFinished() {
        var cursor = SpeechQueueCursor(segments: [])
        XCTAssertTrue(cursor.isFinished)
        XCTAssertNil(cursor.current)
        XCTAssertFalse(cursor.hasNext)
        XCTAssertEqual(cursor.completedUTF16Length, 0)
        XCTAssertEqual(cursor.totalUTF16Length, 0)
        XCTAssertNil(cursor.advance())
        cursor.jump(to: 3)
        XCTAssertTrue(cursor.isFinished)
        XCTAssertNil(cursor.current)
        cursor.restart()
        XCTAssertTrue(cursor.isFinished)
    }

    /// 30 分钟连续听书 + 随机 下一章/上一章/暂停/继续/停止 的游标侧一致性（确定性伪随机，可复现）。
    func testCursorStaysConsistentUnderLongRandomOperations() throws {
        let paragraphs = (0..<40).map { "第\($0)段第一句。第\($0)段第二句，带逗号的句子。第\($0)段最后一句！" }
        let segments = try SpeechQueueBuilder.build(paragraphs: paragraphs)
        XCTAssertGreaterThan(segments.count, 100)

        // 线性同余伪随机数（固定种子）。
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func nextInt(_ upperBound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(upperBound))
        }

        var cursor = SpeechQueueCursor(segments: segments)
        // 30 分钟：按每段约 2 秒，约 900 次推进；其间穿插 50 次随机操作。
        var randomOpsRemaining = 50
        var advances = 0
        var resets = 0
        /// 循环开始时游标已读完（上一步刚好读完本章）的次数：这一步只做“重新开始”，不计推进。
        var finishedAtStartCount = 0

        for step in 0..<900 {
            if randomOpsRemaining > 0, step > 0, step % 15 == 0 {
                randomOpsRemaining -= 1
                switch nextInt(5) {
                case 0, 1: // 暂停/继续：不改变游标
                    break
                case 2: // 下一章（新队列）→ 重置到段 0
                    cursor = SpeechQueueCursor(segments: segments)
                    resets += 1
                case 3: // 重读当前段 / 回到开头
                    cursor.restart()
                    resets += 1
                default: // 停止后从定位恢复：跳到随机合法下标
                    cursor.jump(to: nextInt(segments.count))
                }
            }

            if cursor.isFinished {
                // 读完本章：下一次推进仍保持完成态。
                XCTAssertNil(cursor.advance())
                XCTAssertNil(cursor.current)
                XCTAssertTrue(cursor.isFinished)
                cursor.restart()
                resets += 1
                finishedAtStartCount += 1
                continue
            }

            guard let current = cursor.current else {
                return XCTFail("未完成时 current 不应为 nil")
            }
            XCTAssertTrue(segments.indices.contains(cursor.currentIndex))
            XCTAssertEqual(current, segments[cursor.currentIndex])
            XCTAssertEqual(cursor.completedUTF16Length, SpeechQueueBuilder.completedUTF16Length(of: segments, before: cursor.currentIndex))
            XCTAssertLessThanOrEqual(cursor.completedUTF16Length, cursor.totalUTF16Length)
            XCTAssertEqual(cursor.hasNext, cursor.currentIndex + 1 < segments.count)

            let before = cursor.currentIndex
            cursor.advance()
            advances += 1
            if cursor.isFinished {
                XCTAssertEqual(before, segments.count - 1, "只有最后一段读完才进入完成态")
            } else {
                XCTAssertEqual(cursor.currentIndex, before + 1, "未完成时下标严格 +1")
            }
        }

        XCTAssertEqual(advances + finishedAtStartCount, 900, "每一步要么推进一段，要么在读完状态下重新开始")
        XCTAssertGreaterThan(finishedAtStartCount, 0, "30 分钟内应至少读完本章一次")
        XCTAssertEqual(randomOpsRemaining, 0, "50 次随机操作应全部执行")
        XCTAssertGreaterThan(resets, 0)
        XCTAssertEqual(cursor.segments, segments, "队列内容在整个过程中保持不变")
    }
}
