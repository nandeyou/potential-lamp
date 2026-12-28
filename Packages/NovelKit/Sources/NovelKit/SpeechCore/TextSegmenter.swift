import Foundation

/// 文本分段器（设计方案 4.3）：把段落切成按顺序排列的 `SpeechSegment`。
///
/// 切分规则：
/// 1. 逐段处理，段落之间不合并；
/// 2. 段内先按句末标点切句：`。！？!?…；;`，连续标点与后续右引号 / 右括号归入同一句；
/// 3. 句子 trim 后长度（UTF-16）> 60 时按子句标点 `，,、：:` 切分；
///    子句 trim 后仍 > 120 时按字素簇硬切，每块 ≤ 120 个 UTF-16 码元，不拆代理对 / 组合字符；
/// 4. 只保留 trim 后非空的片段；`range` 用原段落的 UTF-16 下标，`text` 是 `range` 的原子串（只影响范围，不改写字符串）；
/// 5. 段落里若出现换行，换行本身作为边界且不进入任何片段。
///
/// 纯函数、无 AVFoundation 依赖，可在 macOS 上单测。
public enum TextSegmenter {

    /// 句子长度阈值（UTF-16）：trim 后超过该长度才继续按子句切。
    public static let sentenceLengthLimit = 60
    /// 子句长度上限（UTF-16）：仍超过则按字素簇硬切，每块不超过该值。
    public static let clauseLengthLimit = 120

    // MARK: - 公开接口

    /// 把整章段落切成朗读片段；`id` 从 `startingID` 开始连续递增。
    public static func segments(for paragraphs: [String], startingID: Int = 0) -> [SpeechSegment] {
        var result: [SpeechSegment] = []
        result.reserveCapacity(paragraphs.count)
        var nextID = startingID
        for (index, paragraph) in paragraphs.enumerated() {
            let pieces = segments(for: paragraph, paragraphIndex: index, startingID: nextID)
            result.append(contentsOf: pieces)
            nextID += pieces.count
        }
        return result
    }

    /// 把单个段落切成朗读片段；`id` 从 `startingID` 开始连续递增。
    public static func segments(for paragraph: String, paragraphIndex: Int, startingID: Int = 0) -> [SpeechSegment] {
        let ns = paragraph as NSString
        let length = ns.length
        guard length > 0 else { return [] }

        var result: [SpeechSegment] = []
        var nextID = startingID
        let append: (NSRange) -> Void = { range in
            guard range.length > 0 else { return }
            let text = ns.substring(with: range)
            result.append(SpeechSegment(id: nextID, paragraphIndex: paragraphIndex, range: range, text: text))
            nextID += 1
        }

        var sentenceStart = 0
        var index = 0

        while index < length {
            let unit = ns.character(at: index)
            if unit == CharacterCode.lineFeed || unit == CharacterCode.carriageReturn {
                // 换行：边界，不进入片段。
                emitSentence(range: NSRange(location: sentenceStart, length: index - sentenceStart), ns: ns, append: append)
                index += 1
                sentenceStart = index
                continue
            }
            if isSentenceTerminator(unit) {
                index += 1
                while index < length, isSentenceTerminator(ns.character(at: index)) {
                    index += 1
                }
                while index < length, isClosingPunctuation(ns.character(at: index)) {
                    index += 1
                }
                emitSentence(range: NSRange(location: sentenceStart, length: index - sentenceStart), ns: ns, append: append)
                sentenceStart = index
                continue
            }
            index += 1
        }
        emitSentence(range: NSRange(location: sentenceStart, length: length - sentenceStart), ns: ns, append: append)
        return result
    }

    // MARK: - 句子 / 子句 / 硬切

    /// 处理一个原始句子范围：trim 后为空丢弃；≤ 60 直接输出；> 60 进入子句切分。
    private static func emitSentence(range: NSRange, ns: NSString, append: (NSRange) -> Void) {
        guard let trimmed = trimmedRange(of: range, in: ns) else { return }
        if trimmed.length > sentenceLengthLimit {
            emitClauses(in: trimmed, ns: ns, append: append)
        } else {
            append(trimmed)
        }
    }

    /// 在一个已 trim 的长句内按子句标点切分；每个子句 trim 后为空丢弃，> 120 进入硬切。
    private static func emitClauses(in sentence: NSRange, ns: NSString, append: (NSRange) -> Void) {
        let start = sentence.location
        let end = sentence.location + sentence.length
        var clauseStart = start
        var index = start

        while index < end {
            let unit = ns.character(at: index)
            if isClauseTerminator(unit) {
                index += 1
                while index < end, isClauseTerminator(ns.character(at: index)) {
                    index += 1
                }
                while index < end, isClosingPunctuation(ns.character(at: index)) {
                    index += 1
                }
                emitClause(range: NSRange(location: clauseStart, length: index - clauseStart), ns: ns, append: append)
                clauseStart = index
                continue
            }
            index += 1
        }
        emitClause(range: NSRange(location: clauseStart, length: end - clauseStart), ns: ns, append: append)
    }

    /// 处理一个原始子句范围：trim 后为空丢弃；≤ 120 输出；> 120 按字素簇硬切。
    private static func emitClause(range: NSRange, ns: NSString, append: (NSRange) -> Void) {
        guard let trimmed = trimmedRange(of: range, in: ns) else { return }
        if trimmed.length > clauseLengthLimit {
            emitHardCuts(in: trimmed, ns: ns, append: append)
        } else {
            append(trimmed)
        }
    }

    /// 按字素簇硬切：每块 ≤ `clauseLengthLimit` 个 UTF-16 码元，不切断代理对或组合字符；切完再 trim。
    private static func emitHardCuts(in range: NSRange, ns: NSString, append: (NSRange) -> Void) {
        let substring = ns.substring(with: range)
        let base = range.location

        var chunkStart = 0
        var chunkLength = 0

        func flushChunk() {
            guard chunkLength > 0 else { return }
            let raw = NSRange(location: base + chunkStart, length: chunkLength)
            if let trimmed = trimmedRange(of: raw, in: ns) {
                append(trimmed)
            }
            chunkStart += chunkLength
            chunkLength = 0
        }

        for character in substring {
            let unitCount = character.utf16.count
            if chunkLength > 0, chunkLength + unitCount > clauseLengthLimit {
                flushChunk()
            }
            chunkLength += unitCount
        }
        flushChunk()
    }

    // MARK: - Trim

    private static let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted

    /// 去掉范围两端的空白 / 换行（按 UTF-16 下标收缩范围，不改写字符串内部）；全空白返回 nil。
    private static func trimmedRange(of range: NSRange, in ns: NSString) -> NSRange? {
        guard range.length > 0, range.location >= 0, range.location + range.length <= ns.length else { return nil }
        let first = ns.rangeOfCharacter(from: nonWhitespace, options: [], range: range)
        guard first.location != NSNotFound, first.length > 0 else { return nil }
        let last = ns.rangeOfCharacter(from: nonWhitespace, options: .backwards, range: range)
        guard last.location != NSNotFound, last.length > 0 else { return nil }
        let lower = first.location
        let upper = last.location + last.length
        guard upper > lower else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    // MARK: - 标点分类（按 UTF-16 码元）

    private enum CharacterCode {
        static let lineFeed: UInt16 = 0x000A
        static let carriageReturn: UInt16 = 0x000D
    }

    /// 句末标点：。！？!?…；;
    private static let sentenceTerminators: Set<UInt16> = [
        0x3002, // 。
        0xFF01, // ！
        0xFF1F, // ？
        0x0021, // !
        0x003F, // ?
        0x2026, // …
        0xFF1B, // ；
        0x003B  // ;
    ]

    /// 子句标点：，,、：:
    private static let clauseTerminators: Set<UInt16> = [
        0xFF0C, // ，
        0x002C, // ,
        0x3001, // 、
        0xFF1A, // ：
        0x003A  // :
    ]

    /// 紧随标点之后、仍归入同一句 / 子句的右引号、右括号等。
    private static let closingPunctuations: Set<UInt16> = [
        0x201D, // ”
        0x2019, // ’
        0x300D, // 」
        0x300F, // 』
        0xFF09, // ）
        0x0029, // )
        0x3011, // 】
        0x300B, // 》
        0x3009, // 〉
        0x3015, // 〕
        0x0022, // "
        0x0027, // '
        0xFF3D, // ］
        0x005D, // ]
        0xFF5D, // ｝
        0x007D, // }
        0x00BB, // »
        0x203A  // ›
    ]

    private static func isSentenceTerminator(_ unit: UInt16) -> Bool {
        sentenceTerminators.contains(unit)
    }

    private static func isClauseTerminator(_ unit: UInt16) -> Bool {
        clauseTerminators.contains(unit)
    }

    private static func isClosingPunctuation(_ unit: UInt16) -> Bool {
        closingPunctuations.contains(unit)
    }
}
