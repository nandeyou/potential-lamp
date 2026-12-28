import Foundation

/// 正文清洗结果（设计方案 3.4 的输出）。
///
/// `content = paragraphs.joined(separator: "\n")` 是阅读、听书、缓存、位置偏移的唯一文本来源。
public struct CleanedContent: Equatable, Sendable {

    /// 规范化后的非空段落。
    public let paragraphs: [String]
    /// 唯一正文文本（段落以单个 `\n` 连接）。
    public let content: String
    /// 有效非空白字符数。
    public let effectiveCharacterCount: Int

    public init(paragraphs: [String]) {
        self.paragraphs = paragraphs
        self.content = paragraphs.joined(separator: "\n")
        self.effectiveCharacterCount = ParagraphNormalizer.effectiveCharacterCount(self.content)
    }

    /// 从完整正文文本分段（`content` 必须是已规范化的多行文本）。
    public init(content: String) {
        self.init(paragraphs: ParagraphNormalizer.paragraphs(from: content))
    }
}

/// 正文清洗与校验（设计方案 3.4 的固定顺序，与 `clean` 数组的书写顺序无关）：
///
/// 1. 解码在引擎层完成（`CharsetDecoder`）；
/// 2. 解析 HTML + 内置安全清理（`script`/`style`/`noscript`/`template`/`iframe`/`ins`/`svg`/`canvas`/`form`/`button` 与注释，不可关闭）；
/// 3. DOM 清理：按书写顺序执行 `clean` 中的 `css` 步骤（`xpath` → `unsupportedEngine`；`regex` 留到第 5 步）；
/// 4. 正文提取：在清理后的文档上执行 `content.text`（支持管道；CSS 文本保留 `<br>` 与块级边界为换行）；
/// 5. 文本替换：按书写顺序执行 `clean` 中的 `regex` 步骤，对纯文本删除匹配（替换为空串）；
/// 6. 规范化：`ParagraphNormalizer`（`\r\n`/`\r` → `\n`、NBSP/全角空格/Tab → 空格、删除零宽字符、每行 trim、丢空行）；
/// 7. 校验：
///    - 命中登录 / 验证码 / 付费拦截特征（正文或页面标题）→ `AppError.accessRestricted`（不绕过、不缓存）；
///    - 命中“章节不存在 / 内容加载失败”等提示 → `AppError.emptyContent`；
///    - 有效非空白字符 < 20 → `AppError.emptyContent`；
///    - 正文 UTF-8 字节 > 2 MB → `AppError.parsing`（不缓存超长正文）。
public enum ContentCleaner {

    /// 正文有效字符下限（设计方案 3.4 第 7 步）。
    public static let minimumEffectiveCharacters = 20
    /// 单章清洗后正文的字节上限（设计方案 1.6 限额：> 2 MB 不缓存）。
    public static let maximumContentBytes = 2 * 1024 * 1024

    /// 内置安全清理的选择器（不可关闭）。
    static let builtinRemoveSelector = "script, style, noscript, template, iframe, ins, svg, canvas, form, button"

    /// 登录 / 验证码 / 付费拦截特征短语（命中即 `accessRestricted`，只提示原因，不做任何绕过）。
    ///
    /// 选取的是“整句级提示”而不是“登录”“付费”这类单词，避免正文故事内容里正常出现这些词时误判。
    static let accessRestrictedPhrases: [String] = [
        // 登录
        "请登录后阅读", "请登录后继续", "请登录后查看", "请先登录", "登录后阅读", "登录后继续阅读",
        "登录后即可阅读", "登录后即可查看", "登录后才能阅读", "需要登录", "立即登录",
        // 验证码 / 人机校验
        "请输入验证码", "请完成验证", "安全验证", "人机验证", "滑动验证", "验证码验证", "请进行验证", "验证后继续访问",
        // 付费
        "付费阅读", "付费章节", "付费内容", "本章为付费", "本章节为付费", "购买本章", "订阅本章",
        "购买后阅读", "订阅后阅读", "开通VIP", "VIP章节", "VIP会员", "金币不足", "余额不足", "充值后阅读"
    ]

    /// 内容不可用提示短语（命中即 `emptyContent`，文案里带上页面提示）。
    static let unavailablePhrases: [String] = [
        "章节内容获取失败", "内容加载失败", "章节不存在", "该章节已删除", "章节已下架", "页面不存在", "章节已失效"
    ]

    // MARK: - 入口

    /// 对正文页 HTML 执行完整清洗管线。
    ///
    /// - Parameters:
    ///   - html: 已按书源 `charset` 解码后的 HTML 文本。
    ///   - rules: 书源 `rules.content`。
    /// - Throws: `AppError.parsing` / `.unsupportedEngine` / `.accessRestricted` / `.emptyContent`。
    public static func clean(html: String, rules: ContentRules) throws -> CleanedContent {
        // 2. 解析与内置安全清理
        let document = try HTMLDocument.parse(html)
        try document.remove(selector: builtinRemoveSelector)
        document.removeComments()

        // 3. DOM 清理（css / xpath 按书写顺序；regex 留到第 5 步）
        for rule in rules.clean {
            switch rule.engine {
            case .css:
                try document.remove(selector: rule.expr)
            case .xpath:
                throw AppError.unsupportedEngine("xpath")
            case .regex:
                continue
            }
        }

        // 4. 正文提取（支持管道；CSS 文本保留 <br> 与块级边界为换行）
        var text = try Extractors.fieldString(rules.text, in: .document(document))

        // 5. 文本替换：按书写顺序对纯文本删除匹配
        for rule in rules.clean where rule.engine == .regex {
            text = try removeMatches(pattern: rule.expr, flags: rule.flags, in: text)
        }

        // 6. 规范化分段
        let cleaned = CleanedContent(paragraphs: ParagraphNormalizer.paragraphs(from: text))

        // 7. 校验
        let haystack = text + "\n" + document.title()
        if let phrase = firstPhrase(in: haystack, candidates: accessRestrictedPhrases) {
            throw AppError.accessRestricted("页面提示“\(phrase)”，需要登录 / 验证码 / 付费；本应用不做任何绕过，不会缓存该页面")
        }
        if let phrase = firstPhrase(in: haystack, candidates: unavailablePhrases) {
            throw AppError.emptyContent("页面提示“\(phrase)”，未获取到正文")
        }
        let count = cleaned.effectiveCharacterCount
        if count < minimumEffectiveCharacters {
            if cleaned.paragraphs.isEmpty {
                throw AppError.emptyContent("正文为空（选择器可能未匹配、内容被清理规则删空，或页面依赖 JS 渲染）")
            }
            throw AppError.emptyContent("有效字符仅 \(count) 个（至少需要 \(minimumEffectiveCharacters) 个），未写入缓存")
        }
        if cleaned.content.utf8.count > maximumContentBytes {
            throw AppError.parsing("正文清洗后超过单章 2 MB 上限，已拒绝解析且不会缓存")
        }
        return cleaned
    }

    // MARK: - 辅助

    /// 对纯文本删除正则匹配（`clean` 的 regex 步骤）。
    static func removeMatches(pattern: String, flags: String?, in text: String) throws -> String {
        let regex = try RegexExtractor.compile(pattern: pattern, flags: flags)
        let ns = text as NSString
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: ns.length),
            withTemplate: ""
        )
    }

    static func firstPhrase(in text: String, candidates: [String]) -> String? {
        for phrase in candidates where text.contains(phrase) {
            return phrase
        }
        return nil
    }
}
