import XCTest
@testable import NovelKit

/// 文本分段验收（M4 / 设计方案 4.3）：句末标点、子句、字素簇硬切、emoji 不拆代理对、trim 与范围。
final class TextSegmenterTests: XCTestCase {

    private func paragraphs(_ value: String) -> [String] { [value] }

    /// 片段文本必须与原段落子串完全一致（禁止改写）。
    private func assertTextsAreOriginalSubstrings(_ paragraph: String, segments: [SpeechSegment], file: StaticString = #filePath, line: UInt = #line) {
        let ns = paragraph as NSString
        for segment in segments {
            XCTAssertEqual(ns.substring(with: segment.range), segment.text, "text 必须等于段落子串", file: file, line: line)
            XCTAssertFalse(segment.text.isEmpty, file: file, line: line)
            XCTAssertEqual(segment.text.trimmingCharacters(in: .whitespacesAndNewlines), segment.text, "片段两端不应有空白", file: file, line: line)
            XCTAssertEqual(segment.range.length, segment.text.utf16.count, file: file, line: line)
        }
    }

    // MARK: - 句末标点

    func testSentenceSplittingWithClosingQuotes() {
        let text = "“你好。”他说：“再见！”"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["“你好。”", "他说：“再见！”"])
        // “你 好 。 ” = 0..5；他 说 ： “ 再 见 ！ ” = 5..13
        XCTAssertEqual(segments.map(\.range), [NSRange(location: 0, length: 5), NSRange(location: 5, length: 8)])
        XCTAssertEqual(segments.map(\.id), [0, 1])
        XCTAssertEqual(segments.map(\.paragraphIndex), [0, 0])
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testConsecutiveTerminatorsAndClosingQuotesStayTogether() {
        let text = "真的吗？！……“好吧。”"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 2)

        XCTAssertEqual(segments.map(\.text), ["真的吗？！……", "“好吧。”"])
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 7))
        XCTAssertEqual(segments[1].range, NSRange(location: 7, length: 5))
        XCTAssertEqual(segments.map(\.paragraphIndex), [2, 2])
        XCTAssertEqual(segments.map(\.id), [0, 1])
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testEnglishPunctuation() {
        let text = "Hello! How are you? Fine; ok."
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["Hello!", "How are you?", "Fine;", "ok."])
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testShortSentenceWithCommaIsNotSplit() {
        let text = "你好，世界。今天不错，走吧！"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["你好，世界。", "今天不错，走吧！"])
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    // MARK: - 子句（句子 trim 后 > 60 UTF-16）

    func testLongSentenceSplitsByClausePunctuation() {
        // 5 个子句各 14 个汉字 + 标点：7 个汉字 + "，" 重复 5 次 + 结尾 "。"
        let clause = String(repeating: "字", count: 14) + "，"
        let text = String(repeating: clause, count: 5) + "完。"
        let total = text.utf16.count
        XCTAssertGreaterThan(total, TextSegmenter.sentenceLengthLimit)

        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)
        XCTAssertEqual(segments.count, 6)
        for index in 0..<5 {
            XCTAssertEqual(segments[index].text, clause)
            XCTAssertEqual(segments[index].range, NSRange(location: index * 15, length: 15))
        }
        XCTAssertEqual(segments[5].text, "完。")
        XCTAssertEqual(segments[5].range, NSRange(location: 75, length: 2))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testSubClauseAtMost120IsKeptWhole() {
        // 句子总长 80（> 60）→ 按逗号切成 2 个子句，各 ≤ 120，不再硬切。
        let first = String(repeating: "甲", count: 39) + "，"
        let second = String(repeating: "乙", count: 39) + "。"
        let text = first + second
        XCTAssertEqual(text.utf16.count, 80)

        let segments = TextSegmenter.segments(for: text, paragraphIndex: 1)
        XCTAssertEqual(segments.map(\.text), [first, second])
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 40))
        XCTAssertEqual(segments[1].range, NSRange(location: 40, length: 40))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testLongClauseWithoutPunctuationIsHardCut() {
        let text = String(repeating: "字", count: 130) + "。"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text.utf16.count, 120)
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 120))
        XCTAssertEqual(segments[1].text.utf16.count, 11) // 10 个汉字 + "。"
        XCTAssertEqual(segments[1].range, NSRange(location: 120, length: 11))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testHardCutDoesNotSplitEmojiSurrogatePairs() {
        // 每个 😀 是 2 个 UTF-16 码元、1 个字素簇；70 个 = 140 码元 → 硬切 120 + 20。
        let text = String(repeating: "😀", count: 70) + "。"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, String(repeating: "😀", count: 60))
        XCTAssertEqual(segments[0].text.utf16.count, 120)
        XCTAssertEqual(segments[1].text, String(repeating: "😀", count: 10) + "。")
        XCTAssertEqual(segments[1].text.utf16.count, 21) // 10 × 2 + 1（120 + 21 = 141）
        XCTAssertEqual(segments[1].range, NSRange(location: 120, length: 21))
        for segment in segments {
            XCTAssertFalse(segment.text.unicodeScalars.contains("\u{FFFD}"), "不得拆开代理对")
            XCTAssertEqual(segment.range.length, segment.text.utf16.count)
        }
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testHardCutDoesNotSplitCombiningCharacterSequences() {
        // "e" + 组合重音 = 1 个字素簇、2 个 UTF-16 码元；80 个簇 = 160 码元 → 120 + 40。
        let cluster = "e\u{0301}"
        let text = String(repeating: cluster, count: 80)
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, String(repeating: cluster, count: 60))
        XCTAssertEqual(segments[0].text.utf16.count, 120)
        XCTAssertEqual(segments[1].text, String(repeating: cluster, count: 20))
        XCTAssertEqual(segments[1].text.utf16.count, 40)
        XCTAssertEqual(segments[1].range, NSRange(location: 120, length: 40))
        // 切成 2 块后每块字素簇数量正确，说明没有把组合字符拆到下一块。
        XCTAssertEqual(segments[0].text.count, 60)
        XCTAssertEqual(segments[1].text.count, 20)
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testHardCutTrimsWhitespaceAtCutBoundaries() {
        // 子句 = "a" + 200 个空格 + "b"（202 码元）：硬切 120/82，块两端空白被 trim 掉。
        let text = "a" + String(repeating: " ", count: 200) + "b"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["a", "b"])
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 1))
        XCTAssertEqual(segments[1].range, NSRange(location: 201, length: 1))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    // MARK: - 空段 / 空白 / 换行 / trim

    func testEmptyAndWhitespaceOnlyParagraphsProduceNoSegments() {
        XCTAssertTrue(TextSegmenter.segments(for: "", paragraphIndex: 0).isEmpty)
        XCTAssertTrue(TextSegmenter.segments(for: "   \t  \u{3000}", paragraphIndex: 0).isEmpty)
        XCTAssertTrue(TextSegmenter.segments(for: "\n\r\n", paragraphIndex: 0).isEmpty)
        XCTAssertTrue(TextSegmenter.segments(for: ["", "   "], startingID: 0).isEmpty)
    }

    func testTrimShrinksRangeWithoutRewritingText() {
        let text = "  你好。  "
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].text, "你好。")
        XCTAssertEqual(segments[0].range, NSRange(location: 2, length: 3))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testNewlineActsAsBoundaryAndIsExcluded() {
        let text = "第一句\n第二句。"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["第一句", "第二句。"])
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 3))
        XCTAssertEqual(segments[1].range, NSRange(location: 4, length: 4))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    func testWhitespaceInsideSentenceIsPreservedInRange() {
        let text = "Hello world! Next one?"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertEqual(segments.map(\.text), ["Hello world!", "Next one?"])
        // "Hello world!" = 0..12；空格在 12；"Next one?" = 13..22
        XCTAssertEqual(segments[0].range, NSRange(location: 0, length: 12))
        XCTAssertEqual(segments[1].range, NSRange(location: 13, length: 9))
        assertTextsAreOriginalSubstrings(text, segments: segments)
    }

    // MARK: - 多段与 ID

    func testSegmentsAcrossParagraphsKeepSequentialIDs() {
        let paragraphs = ["第一段第一句。第一段第二句！", "第二段。", "   ", "最后一段没有句号"]
        let segments = TextSegmenter.segments(for: paragraphs, startingID: 3)

        XCTAssertEqual(segments.map(\.id), [3, 4, 5, 6])
        XCTAssertEqual(segments.map(\.paragraphIndex), [0, 0, 1, 3])
        XCTAssertEqual(segments.map(\.text), ["第一段第一句。", "第一段第二句！", "第二段。", "最后一段没有句号"])
        XCTAssertEqual(segments[3].range, NSRange(location: 0, length: 8))
    }

    func testSegmentsForSingleParagraphStartsAtZeroByDefault() {
        let segments = TextSegmenter.segments(for: "一。二。", paragraphIndex: 5)
        XCTAssertEqual(segments.map(\.id), [0, 1])
        XCTAssertEqual(segments.map(\.paragraphIndex), [5, 5])
    }

    // MARK: - 混合长文本

    func testMixedTextKeepsCoverageInOrder() {
        let text = "开头。" + String(repeating: "长句，", count: 12) + String(repeating: "尾", count: 130) + "。结束？"
        let segments = TextSegmenter.segments(for: text, paragraphIndex: 0)

        XCTAssertGreaterThan(segments.count, 4)
        assertTextsAreOriginalSubstrings(text, segments: segments)
        // 顺序覆盖：每个片段的 range 严格递增且互不重叠。
        var previousEnd = 0
        for segment in segments {
            XCTAssertGreaterThanOrEqual(segment.range.location, previousEnd)
            XCTAssertLessThanOrEqual(segment.range.length, TextSegmenter.clauseLengthLimit)
            previousEnd = segment.range.location + segment.range.length
        }
        XCTAssertEqual(segments.map(\.id), Array(0..<segments.count))
        // 覆盖所有非空白字符：把片段按顺序拼起来（去掉空白后）等于原文去掉空白。
        let strippedOriginal = text.filter { !$0.isWhitespace }
        let strippedSegments = segments.map(\.text).joined().filter { !$0.isWhitespace }
        XCTAssertEqual(strippedSegments.count, strippedOriginal.count)
    }
}
