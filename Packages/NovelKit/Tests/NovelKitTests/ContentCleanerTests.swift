import XCTest
@testable import NovelKit

/// 正文清洗管线验收（设计方案 3.4 / M2 验收：广告与脚本清理、段落规范化、有效长度与拦截特征）。
final class ContentCleanerTests: XCTestCase {

    // MARK: - 辅助

    private func cssField(_ selector: String) -> Field {
        .single(.shorthand(engine: .css, expr: selector))
    }

    private func contentRules(clean: [CleanRule] = [], text: Field) -> ContentRules {
        ContentRules(url: nil, clean: clean, text: text)
    }

    private func clean(_ html: String, clean rules: [CleanRule] = [], text: Field) throws -> CleanedContent {
        try ContentCleaner.clean(html: html, rules: contentRules(clean: rules, text: text))
    }

    // MARK: - 夹具：广告章节完整清洗

    func testCleanChapterFixtureRemovesScriptsStylesAndAdLines() throws {
        let rules = contentRules(
            clean: [
                CleanRule(engine: .css, expr: "aside.ad, div.ad, script, style"),
                CleanRule(engine: .regex, expr: "请收藏本站[^\\n]*", flags: "i")
            ],
            text: cssField("#chapter-content")
        )
        let html = try Fixture.text("chapter_ads.html")
        let cleaned = try ContentCleaner.clean(html: html, rules: rules)

        XCTAssertEqual(cleaned.paragraphs, [
            "夜色像一块被反复擦拭的玻璃，贴在星海小镇的上空。",
            "少年提着一盏旧灯，沿着石阶慢慢走向海边。",
            "潮水一阵一阵地涌上来，把月光揉碎在脚边。",
            "他弯下腰，在潮湿的沙砾间看见一点微弱的蓝光。",
            "那光并不刺眼，却像在等待某个人的到来。"
        ])
        // content = paragraphs.joined(separator: "\n")
        XCTAssertEqual(cleaned.content, cleaned.paragraphs.joined(separator: "\n"))
        XCTAssertEqual(CleanedContent(content: cleaned.content), cleaned)
        XCTAssertFalse(cleaned.content.contains("\n\n"))

        // 脚本、样式、广告、表单、iframe、ins、注释、noscript 全部不进入正文
        for forbidden in [
            "广告", "wrong content", "document.write", "window.__ads", "color: #333",
            "请收藏本站", "提交评论", "form value", "iframe fallback", "ins ad text", "HTML 注释"
        ] {
            XCTAssertFalse(cleaned.content.contains(forbidden), "正文不应包含：\(forbidden)")
        }

        // 有效字符数 = 去空白后的字符数，且远高于 20
        let manualCount = cleaned.content.filter { !$0.isWhitespace }.count
        XCTAssertEqual(cleaned.effectiveCharacterCount, manualCount)
        XCTAssertGreaterThanOrEqual(cleaned.effectiveCharacterCount, ContentCleaner.minimumEffectiveCharacters)
    }

    func testCleanWithoutDOMRulesStillRemovesBuiltinHiddenTagsAndComments() throws {
        let html = """
        <html><head><title>内置清理</title></head><body>
        <div id="c">
          <p>足够长的正文段落一，用来验证内置清理会去掉不可见内容。</p>
          <!-- secret-comment -->
          <script>badScript()</script>
          <style>.badStyle { color: red }</style>
          <noscript>noscript-text</noscript>
          <template>template-text</template>
          <iframe src="https://ads.example.net/f">iframe-text</iframe>
          <ins>ins-text</ins>
          <svg><text>svg-text</text></svg>
          <canvas>canvas-text</canvas>
          <form>form-text</form>
          <button>button-text</button>
          <p>足够长的正文段落二，继续凑足有效字符的数量要求。</p>
        </div>
        </body></html>
        """
        let cleaned = try clean(html, text: cssField("div#c"))
        XCTAssertEqual(cleaned.paragraphs.count, 2)
        for forbidden in [
            "secret-comment", "badScript", "badStyle", "noscript-text", "template-text",
            "iframe-text", "ins-text", "svg-text", "canvas-text", "form-text", "button-text"
        ] {
            XCTAssertFalse(cleaned.content.contains(forbidden), "正文不应包含：\(forbidden)")
        }
        XCTAssertTrue(cleaned.paragraphs[0].hasPrefix("足够长的正文段落一"))
        XCTAssertTrue(cleaned.paragraphs[1].hasPrefix("足够长的正文段落二"))
    }

    // MARK: - 规范化

    func testBreakTagsEntitiesAndWhitespaceAreNormalized() throws {
        let html = "<div id=\"c\">第一行&amp;内容<br>第二行&nbsp;继续&ldquo;引用&rdquo;，这里凑够二十个有效字符以上用于校验。</div>"
        let cleaned = try clean(html, text: cssField("#c"))
        XCTAssertEqual(cleaned.paragraphs.count, 2)
        XCTAssertEqual(cleaned.paragraphs[0], "第一行&内容")
        XCTAssertEqual(cleaned.paragraphs[1], "第二行 继续“引用”，这里凑够二十个有效字符以上用于校验。")
    }

    func testRegexCleanRunsOnPlainTextInWrittenOrder() throws {
        let html = "<div id=\"c\">第一章 正文开始 123 广告ABC 后面还有足够长的正文内容用来通过二十字符的有效长度校验。</div>"
        let cleaned = try clean(
            html,
            clean: [
                CleanRule(engine: .regex, expr: "ABC"),
                CleanRule(engine: .regex, expr: "[0-9]+")
            ],
            text: cssField("#c")
        )
        XCTAssertFalse(cleaned.content.contains("123"))
        XCTAssertFalse(cleaned.content.contains("ABC"))
        XCTAssertTrue(cleaned.content.contains("第一章 正文开始"))
        XCTAssertTrue(cleaned.content.contains("后面还有足够长的正文内容"))
        // 数字与字母被删后留下的连续空格被压缩
        XCTAssertFalse(cleaned.content.contains("  "))
    }

    func testXPathCleanRuleIsUnsupportedWhenEngineDisabled() {
        let html = "<div id=\"c\">足够长的正文内容足够长的正文内容足够长的正文内容。</div>"
        assertAppError(
            try clean(html, clean: [CleanRule(engine: .xpath, expr: "//div[@id='ad']")], text: cssField("#c"))
        ) { error in
            XCTAssertEqual(error, .unsupportedEngine("xpath"))
        }
    }

    // MARK: - 有效长度与空内容

    func testMinimumEffectiveCharactersThreshold() throws {
        let twenty = "一二三四五六七八九十一二三四五六七八九十"
        XCTAssertEqual(twenty.count, 20)
        let passed = try clean("<div id=\"c\">\(twenty)</div>", text: cssField("#c"))
        XCTAssertEqual(passed.paragraphs, [twenty])
        XCTAssertEqual(passed.effectiveCharacterCount, 20)

        // 19 个有效字符 + 空白：不达标
        assertAppError(try clean("<div id=\"c\">一二三四五六七八九十 一二三四五六七八九</div>", text: cssField("#c"))) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("19"), message)
            XCTAssertTrue(message.contains("20"), message)
        }
    }

    func testShortContentIsEmptyContent() {
        assertAppError(try clean("<html><body><div id=\"c\">太短了</div></body></html>", text: cssField("#c"))) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("有效字符仅 3 个"), message)
        }
    }

    func testEmptySelectorMatchIsEmptyContent() {
        let html = "<html><body><div id=\"c\">足够长的正文内容足够长的正文内容足够长的正文内容。</div></body></html>"
        assertAppError(try clean(html, text: cssField("#missing"))) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("正文为空"), message)
        }
    }

    func testJSPlaceholderPageIsEmptyContent() {
        // 只有脚本输出正文的占位页：脚本被内置清理移除后没有任何文本
        let html = """
        <html><body><div id="content"><script>document.write("本章正文由脚本动态加载")</script></div></body></html>
        """
        assertAppError(try clean(html, text: cssField("#content"))) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("正文为空"), message)
        }
    }

    // MARK: - 访问受限特征

    func testLoginNoticePageIsAccessRestricted() {
        let html = "<html><body><div id=\"c\">请登录后阅读本章完整内容。</div></body></html>"
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .accessRestricted(message) = error else { return XCTFail("应为 accessRestricted，实际 \(error)") }
            XCTAssertTrue(message.contains("请登录后阅读"), message)
            XCTAssertTrue(message.contains("绕过"), message)
        }
    }

    func testPaywallNoticeIsAccessRestrictedEvenWithLongerText() {
        let html = """
        <html><body><div id="c">本章为付费章节，试读部分到此结束。作者的话：感谢各位读者一直以来的支持和陪伴，后续剧情更加精彩，请前往正版渠道购买本章后阅读完整内容，感谢理解与支持。</div></body></html>
        """
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .accessRestricted(message) = error else { return XCTFail("应为 accessRestricted，实际 \(error)") }
            XCTAssertTrue(message.contains("付费章节") || message.contains("购买本章"), message)
        }
    }

    func testCaptchaNoticeIsAccessRestricted() {
        let html = "<html><body><div id=\"c\">请完成验证后继续访问。</div></body></html>"
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .accessRestricted(message) = error else { return XCTFail("应为 accessRestricted，实际 \(error)") }
            XCTAssertTrue(message.contains("验证"), message)
        }
    }

    func testAccessRestrictedDetectedFromPageTitle() {
        let html = """
        <html><head><title>请先登录 - 示例书城</title></head><body>
        <div id="c">这里是一段看起来正常的正文内容，长度也超过二十个字符，但页面标题提示需要登录后才能查看。</div>
        </body></html>
        """
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .accessRestricted(message) = error else { return XCTFail("应为 accessRestricted，实际 \(error)") }
            XCTAssertTrue(message.contains("请先登录"), message)
        }
    }

    func testUnavailableNoticeIsEmptyContentWithPageHint() {
        let html = "<html><body><div id=\"c\">章节内容获取失败，请稍后再试。</div></body></html>"
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("章节内容获取失败"), message)
        }
    }

    func testNormalNovelTextMentioningLoginIsNotFlagged() throws {
        // 正文里正常出现“登录”“付费”等单词，但没有整句级拦截提示 → 不应误判为受限
        let html = """
        <html><body><div id="c">
        <p>他登录了那个多年不用的旧账号，系统提示需要付费才能解锁全部的云端存档。</p>
        <p>犹豫片刻之后，他还是关掉了页面，转身走回雨里的长街，心里想着那本没有写完的旧书。</p>
        </div></body></html>
        """
        let cleaned = try clean(html, text: cssField("#c"))
        XCTAssertEqual(cleaned.paragraphs.count, 2)
        XCTAssertTrue(cleaned.content.contains("他登录了那个多年不用的旧账号"))
    }

    // MARK: - 超长正文上限

    func testOversizedContentIsRejected() {
        // 150 段 × 5000 字 ≈ 2.25 MB（UTF-8 每字 3 字节）
        let paragraph = String(repeating: "文", count: 5000)
        let body = Array(repeating: paragraph, count: 150).joined(separator: "<br>")
        let html = "<html><body><div id=\"c\">\(body)</div></body></html>"
        assertAppError(try clean(html, text: cssField("#c"))) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("2 MB"), message)
        }
    }
}
