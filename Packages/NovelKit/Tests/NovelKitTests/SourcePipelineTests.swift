import XCTest
@testable import NovelKit

/// 书源管线端到端验收（设计方案 3.2–3.4 / 3.7 / M2 验收）：
/// 用示例源结构对夹具走通 搜索 → 详情 → 目录 → 正文；GBK 源；错误分类；测试书源四阶段报告与“只更新测试字段”。
/// 全部使用 `URLProtocol` 桩，不访问真实网络。
final class SourcePipelineTests: XCTestCase {

    private let searchURL = "https://books.example.com/api/search?q=%E6%B5%8B%E8%AF%95"
    private let detailURL = "https://books.example.com/book/1001"
    private let chapter1URL = "https://books.example.com/book/1001/1.html"
    private let chapter2URL = "https://books.example.com/book/1001/2.html"
    private let chapter3URL = "https://books.example.com/book/1001/3.html"
    private let chapter4URL = "https://books.example.com/book/1001/4.html"

    private let expectedParagraphs = [
        "夜色像一块被反复擦拭的玻璃，贴在星海小镇的上空。",
        "少年提着一盏旧灯，沿着石阶慢慢走向海边。",
        "潮水一阵一阵地涌上来，把月光揉碎在脚边。",
        "他弯下腰，在潮湿的沙砾间看见一点微弱的蓝光。",
        "那光并不刺眼，却像在等待某个人的到来。"
    ]

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        stubExampleSite()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - 辅助

    private func stubExampleSite() {
        StubURLProtocol.registry.stub(url: searchURL, .json(try! Fixture.text("api.json")))
        StubURLProtocol.registry.stub(url: detailURL, .html(try! Fixture.text("detail.html")))
        StubURLProtocol.registry.stub(url: chapter1URL, .html(try! Fixture.text("chapter_ads.html")))
        StubURLProtocol.registry.stub(
            url: chapter2URL,
            .html("<html><body><div id=\"chapter-content\"><p>太短了</p></div></body></html>")
        )
        StubURLProtocol.registry.stub(
            url: chapter3URL,
            .html("<html><body><div id=\"chapter-content\"><p>请登录后阅读本章完整内容。</p></div></body></html>")
        )
    }

    private func makeEngine() -> BookSourceEngine {
        let client = HTTPClient(
            configuration: HTTPClient.Configuration(retryBaseDelay: 0.005),
            session: StubURLProtocol.makeSession()
        )
        return BookSourceEngine(client: client, scheduler: RequestScheduler())
    }

    /// 示例书源（默认把 minIntervalMs 改为 0 以加快测试；其余结构与夹具示例完全一致）。
    private func exampleSource(minIntervalMs: Int = 0, retries: Int? = nil, mutate: ((inout [String: Any]) -> Void)? = nil) throws -> BookSource {
        var object = try SourceTestSupport.exampleDictionary()
        var request = object["request"] as? [String: Any] ?? [:]
        request["minIntervalMs"] = minIntervalMs
        if let retries {
            request["retries"] = retries
        }
        object["request"] = request
        mutate?(&object)
        return try SourceNormalizer.prepare(jsonText: try SourceTestSupport.jsonString(object), now: 1000)
    }

    /// 使用 GBK 编码关键词、auto 解码的 CSS 书源（验证 GBK 搜索词编码 + meta 嗅探 + 相对详情链接）。
    private func makeGBKSource() throws -> BookSource {
        let object: [String: Any] = [
            "schemaVersion": 1,
            "id": "gbk-test",
            "name": "GBK 测试源",
            "enabled": true,
            "charset": "auto",
            "queryCharset": "gbk",
            "baseUrl": "https://gbk.example.com",
            "searchUrl": "https://gbk.example.com/search?q={{keyword}}",
            "headers": [String: String](),
            "request": ["timeoutSeconds": 10, "retries": 0, "minIntervalMs": 0],
            "rules": [
                "search": [
                    "list": "css:ul.results li",
                    "name": "css:a",
                    "author": "css:span.author",
                    "detailUrl": ["engine": "css", "expr": "a", "attr": "href"]
                ],
                "detail": [
                    "name": "css:h1",
                    "author": "css:.author",
                    "intro": "css:.intro",
                    "coverUrl": "css:img",
                    "tocUrl": "{{bookUrl}}"
                ],
                "toc": [
                    "list": "css:#toc li",
                    "name": "css:a",
                    "url": ["engine": "css", "expr": "a", "attr": "href"]
                ],
                "content": [
                    "url": "{{chapterUrl}}",
                    "clean": [Any](),
                    "text": "css:#content"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try SourceNormalizer.prepare(data: data, now: 1000)
    }

    private func detail(for source: BookSource, engine: BookSourceEngine, url: String? = nil) async throws -> BookDetailInfo {
        try await engine.detail(source: source, bookURL: URL(string: url ?? detailURL)!)
    }

    // MARK: - 搜索

    func testSearchParsesJSONFixtureAndSkipsItemWithoutDetailURL() async throws {
        let engine = makeEngine()
        let source = try exampleSource()

        let results = try await engine.search(source: source, keyword: "测试")
        XCTAssertEqual(results.count, 2)

        let first = results[0]
        XCTAssertEqual(first.name, "星海拾遗")
        XCTAssertEqual(first.author, "林间客")
        XCTAssertEqual(first.detailURL.absoluteString, detailURL)
        XCTAssertEqual(first.latestChapter, "第十二章 归途")
        XCTAssertEqual(first.sourceID, "example-public")

        let second = results[1]
        XCTAssertEqual(second.name, "雾中灯塔")
        XCTAssertEqual(second.author, "沈青")
        XCTAssertEqual(second.detailURL.absoluteString, "https://books.example.com/book/1002")
        XCTAssertEqual(second.latestChapter, "第三章 潮声")

        // 关键词按 queryCharset（UTF-8）百分号编码；请求头来自书源；User-Agent 来自 request.userAgent
        let requests = StubURLProtocol.registry.requests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].url?.absoluteString, searchURL)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "User-Agent"), "NovelReader/1.0 (personal reader)")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Accept"), "application/json, text/html;q=0.9, */*;q=0.5")
    }

    func testSearchWithEmptyListReturnsNoResults() async throws {
        let emptyURL = "https://books.example.com/api/search?q=%E7%A9%BA"
        StubURLProtocol.registry.stub(url: emptyURL, .json(#"{"data":{"items":[]}}"#))
        let source = try exampleSource()
        let results = try await makeEngine().search(source: source, keyword: "空")
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - 详情

    func testDetailParsesFieldsAndResolvesRelativeCoverAndTOC() async throws {
        let engine = makeEngine()
        let source = try exampleSource()

        let info = try await detail(for: source, engine: engine)
        XCTAssertEqual(info.name, "星海拾遗")
        XCTAssertEqual(info.author, "林间客")
        XCTAssertEqual(
            info.intro,
            "第一段：少年在星海边捡到一枚会发光的碎片。\n第二段：碎片指引他踏上寻找失落灯塔的旅途。"
        )
        // 相对地址 "../covers/1001.jpg" 以详情页最终 URL 为基准解析
        XCTAssertEqual(info.coverURL?.absoluteString, "https://books.example.com/covers/1001.jpg")
        // tocUrl 模板 "{{bookUrl}}" = 详情页最终 URL
        XCTAssertEqual(info.tocURL.absoluteString, detailURL)
        XCTAssertEqual(info.finalURL.absoluteString, detailURL)
    }

    func testDetailWithAllEmptyFieldsFailsWithParsingError() async throws {
        let emptyURL = "https://books.example.com/book/blank"
        StubURLProtocol.registry.stub(
            url: emptyURL,
            .html("<html><head><title>占位页</title></head><body><div id=\"app\"></div><script>render()</script></body></html>")
        )
        let source = try exampleSource()
        await expectAppError({
            try await self.makeEngine().detail(source: source, bookURL: URL(string: emptyURL)!)
        }) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("详情页"), message)
        }
    }

    // MARK: - 目录

    func testTOCResolvesRelativeChapterURLsAndSkipsEmptyItems() async throws {
        let engine = makeEngine()
        let source = try exampleSource()
        let info = try await detail(for: source, engine: engine)

        let entries = try await engine.toc(source: source, detail: info)
        XCTAssertEqual(entries.map(\.name), ["第一章 星海之畔", "第二章 发光的碎片", "第三章 灯塔的方向"])
        // "/book/1001/1.html"（根相对）与 "1001/3.html"（相对目录页最终 URL）都解析为绝对地址
        XCTAssertEqual(entries.map(\.url.absoluteString), [chapter1URL, chapter2URL, chapter3URL])
    }

    func testTOCUsesTOCURLTemplateAndResolvesChaptersAgainstTOCFinalURL() async throws {
        // 独立目录页：tocUrl = "{{bookUrl}}/toc.html"，toc.url 相对目录页最终 URL
        let tocURLString = "https://books.example.com/book/1002/toc.html"
        StubURLProtocol.registry.stub(url: "https://books.example.com/book/1002", .html(try Fixture.text("detail.html")))
        StubURLProtocol.registry.stub(url: tocURLString, .html(try Fixture.text("toc.html")))

        let source = try exampleSource { object in
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "{{bookUrl}}/toc.html")
            SourceTestSupport.setRule(&object, "toc", "list", "css:ul.toc li")
            SourceTestSupport.setRule(&object, "toc", "name", "css:a.ch")
            SourceTestSupport.setRule(&object, "toc", "url", ["engine": "css", "expr": "a.ch", "attr": "href"])
        }
        let engine = makeEngine()
        let info = try await detail(for: source, engine: engine, url: "https://books.example.com/book/1002")
        XCTAssertEqual(info.tocURL.absoluteString, tocURLString)

        let entries = try await engine.toc(source: source, detail: info)
        XCTAssertEqual(entries.map(\.name), ["第一章 星海之畔", "第二章 发光的碎片", "第三章 灯塔的方向"])
        XCTAssertEqual(entries.map(\.url.absoluteString), [
            "https://books.example.com/book/1002/chapters/1.html",
            "https://books.example.com/book/1002/chapters/2.html",
            "https://books.example.com/book/1002/chapters/3.html"
        ])
        // 请求序列：详情页 → 目录页
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), ["https://books.example.com/book/1002", tocURLString])
    }

    func testEmptyTOCListThrowsParsingError() async throws {
        let tocURLString = "https://books.example.com/book/1002/toc.html"
        StubURLProtocol.registry.stub(url: "https://books.example.com/book/1002", .html(try Fixture.text("detail.html")))
        StubURLProtocol.registry.stub(url: tocURLString, .html("<html><body><ul class=\"toc\"></ul></body></html>"))

        let source = try exampleSource { object in
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "{{bookUrl}}/toc.html")
            SourceTestSupport.setRule(&object, "toc", "list", "css:ul.toc li")
        }
        let engine = makeEngine()
        let info = try await detail(for: source, engine: engine, url: "https://books.example.com/book/1002")
        await expectAppError({
            try await engine.toc(source: source, detail: info)
        }) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("目录为空"), message)
        }
    }

    // MARK: - 正文

    func testContentCleansChapterFixture() async throws {
        let engine = makeEngine()
        let source = try exampleSource()
        let info = try await detail(for: source, engine: engine)
        let entries = try await engine.toc(source: source, detail: info)

        let content = try await engine.content(source: source, bookURL: info.finalURL, chapterURL: entries[0].url)
        XCTAssertEqual(content.paragraphs, expectedParagraphs)
        XCTAssertEqual(content.content, expectedParagraphs.joined(separator: "\n"))
        XCTAssertEqual(content.effectiveCharacterCount, content.content.filter { !$0.isWhitespace }.count)
        XCTAssertGreaterThanOrEqual(content.effectiveCharacterCount, ContentCleaner.minimumEffectiveCharacters)
        XCTAssertEqual(content.pageURL.absoluteString, chapter1URL)
        XCTAssertFalse(content.content.contains("请收藏本站"))
        XCTAssertFalse(content.content.contains("wrong content"))
    }

    func testContentPaywallOrLoginPageIsAccessRestricted() async throws {
        let engine = makeEngine()
        let source = try exampleSource()
        let info = try await detail(for: source, engine: engine)
        let entries = try await engine.toc(source: source, detail: info)

        await expectAppError({
            try await engine.content(source: source, bookURL: info.finalURL, chapterURL: entries[2].url)
        }) { error in
            guard case let .accessRestricted(message) = error else { return XCTFail("应为 accessRestricted，实际 \(error)") }
            XCTAssertTrue(message.contains("请登录后阅读"), message)
        }
    }

    func testContentTooShortPageIsEmptyContent() async throws {
        let engine = makeEngine()
        let source = try exampleSource()
        let info = try await detail(for: source, engine: engine)
        let entries = try await engine.toc(source: source, detail: info)

        await expectAppError({
            try await engine.content(source: source, bookURL: info.finalURL, chapterURL: entries[1].url)
        }) { error in
            guard case let .emptyContent(message) = error else { return XCTFail("应为 emptyContent，实际 \(error)") }
            XCTAssertTrue(message.contains("有效字符仅 3 个"), message)
        }
    }

    func testContentURLTemplateFetchesTemplatedPage() async throws {
        let templatedURL = chapter1URL + "?page=1"
        StubURLProtocol.registry.stub(url: templatedURL, .html(try Fixture.text("chapter_ads.html")))

        let source = try exampleSource { object in
            SourceTestSupport.setRule(&object, "content", "url", "{{chapterUrl}}?page=1")
        }
        let content = try await makeEngine().content(
            source: source,
            bookURL: URL(string: detailURL)!,
            chapterURL: URL(string: chapter1URL)!
        )
        XCTAssertEqual(content.paragraphs, expectedParagraphs)
        XCTAssertEqual(content.pageURL.absoluteString, templatedURL)
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [templatedURL])
    }

    func testContentURLExtractorResolvesCanonicalPageAndFetchesIt() async throws {
        // 章节页里有 canonical 链接指向真实正文页：content.url 提取器先取章节页，再取 canonical 页
        let canonicalChapterURL = "https://books.example.com/book/1001/3.html"
        StubURLProtocol.registry.stub(
            url: canonicalChapterURL,
            .html("<html><head><link rel=\"canonical\" href=\"/book/1001/4.html\"></head><body><div id=\"chapter-content\"><p>跳转页占位，正文在规范页。</p></div></body></html>")
        )
        StubURLProtocol.registry.stub(url: chapter4URL, .html(try Fixture.text("chapter_ads.html")))

        let source = try exampleSource { object in
            SourceTestSupport.setRule(&object, "content", "url", ["engine": "css", "expr": "link[rel=canonical]", "attr": "href"])
        }
        let content = try await makeEngine().content(
            source: source,
            bookURL: URL(string: detailURL)!,
            chapterURL: URL(string: canonicalChapterURL)!
        )
        XCTAssertEqual(content.paragraphs, expectedParagraphs)
        XCTAssertEqual(content.pageURL.absoluteString, chapter4URL)
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [canonicalChapterURL, chapter4URL])
    }

    func testContentURLExtractorFallsBackToChapterPageWhenExtractionEmpty() async throws {
        StubURLProtocol.registry.stub(
            url: chapter3URL,
            .html(try Fixture.text("chapter_ads.html"))
        )
        let source = try exampleSource { object in
            SourceTestSupport.setRule(&object, "content", "url", ["engine": "css", "expr": "link[rel=canonical]", "attr": "href"])
        }
        let content = try await makeEngine().content(
            source: source,
            bookURL: URL(string: detailURL)!,
            chapterURL: URL(string: chapter3URL)!
        )
        XCTAssertEqual(content.paragraphs, expectedParagraphs)
        XCTAssertEqual(content.pageURL.absoluteString, chapter3URL)
        // 复用已取到的章节页，不重复请求
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [chapter3URL])
    }

    // MARK: - 测试书源（四阶段报告）

    func testSourceTesterReportsFourStagesAndOnlyUpdatesTestFields() async throws {
        let database = try AppDatabase.inMemory()
        let sourceRepository = BookSourceRepository(writer: database.writer)
        let bookRepository = BookRepository(writer: database.writer)
        let chapterRepository = ChapterRepository(writer: database.writer)
        let cacheRepository = CacheRepository(writer: database.writer)

        let source = try exampleSource()
        let stored = try sourceRepository.upsert(source)
        XCTAssertNil(stored.lastTestedAt)

        let tester = SourceTester(engine: makeEngine())
        let report = await tester.test(source: stored, keyword: "测试", now: 11111)

        XCTAssertTrue(report.passed)
        XCTAssertNil(report.failedStage)
        XCTAssertNil(report.errorSummary)
        XCTAssertEqual(report.sourceID, stored.id)
        XCTAssertEqual(report.keyword, "测试")
        XCTAssertEqual(report.testedAt, 11111)
        XCTAssertEqual(report.requestCount, 4)
        XCTAssertEqual(report.steps.map(\.stage), [.search, .detail, .toc, .content])
        XCTAssertEqual(report.steps.map(\.status), [.passed, .passed, .passed, .passed])

        // 四阶段各 1 次请求：搜索 → 详情 → 目录（同页）→ 第一章正文
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [searchURL, detailURL, detailURL, chapter1URL])

        let summaries = report.steps.map(\.summary)
        XCTAssertTrue(summaries[0].contains("2 条结果"), summaries[0])
        XCTAssertTrue(summaries[0].contains("星海拾遗"), summaries[0])
        XCTAssertTrue(summaries[1].contains("书名：星海拾遗"), summaries[1])
        XCTAssertTrue(summaries[1].contains("作者：林间客"), summaries[1])
        XCTAssertTrue(summaries[1].contains("封面：有"), summaries[1])
        XCTAssertTrue(summaries[2].contains("3 章"), summaries[2])
        XCTAssertTrue(summaries[2].contains("第一章 星海之畔"), summaries[2])
        XCTAssertTrue(summaries[3].contains("有效字符"), summaries[3])
        XCTAssertTrue(summaries[3].contains("段落 5"), summaries[3])

        // 测试本身不写库
        XCTAssertNil(try sourceRepository.fetch(id: stored.id)?.lastTestedAt)
        XCTAssertEqual(try bookRepository.count(), 0)
        XCTAssertEqual(try chapterRepository.count(bookID: "any-book"), 0)
        XCTAssertEqual(try cacheRepository.count(), 0)

        // 记录测试结果：只更新 last_tested_at / last_test_ok / last_error
        let recorded = try await tester.testAndRecord(source: stored, in: sourceRepository, keyword: "测试", now: 22222)
        XCTAssertTrue(recorded.passed)
        let reloaded = try XCTUnwrap(try sourceRepository.fetch(id: stored.id))
        XCTAssertEqual(reloaded.lastTestedAt, 22222)
        XCTAssertEqual(reloaded.lastTestOK, true)
        XCTAssertNil(reloaded.lastError)
        XCTAssertEqual(reloaded.enabled, true)
        XCTAssertEqual(reloaded.updatedAt, stored.updatedAt)
        XCTAssertEqual(reloaded.createdAt, stored.createdAt)
        XCTAssertEqual(reloaded.rawJSON, stored.rawJSON)

        // 不写 Book / Chapter / Cache
        XCTAssertEqual(try bookRepository.count(), 0)
        XCTAssertEqual(try chapterRepository.count(bookID: "any-book"), 0)
        XCTAssertEqual(try cacheRepository.count(), 0)
    }

    func testSourceTesterStopsAtFailedStageAndRecordsFailureSummary() async throws {
        let database = try AppDatabase.inMemory()
        let sourceRepository = BookSourceRepository(writer: database.writer)
        let source = try exampleSource { object in
            // 搜索列表选择器改成匹配不到任何东西
            SourceTestSupport.setRule(&object, "search", "list", "css:.no-such-item")
        }
        let stored = try sourceRepository.upsert(source)

        let tester = SourceTester(engine: makeEngine())
        let report = try await tester.testAndRecord(source: stored, in: sourceRepository, keyword: "测试", now: 33333)

        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.failedStage, .search)
        XCTAssertEqual(report.steps.map(\.status), [.failed, .skipped, .skipped, .skipped])
        XCTAssertEqual(report.requestCount, 1)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
        XCTAssertNotNil(report.errorSummary)
        XCTAssertTrue(report.errorSummary?.hasPrefix("搜索：") ?? false, report.errorSummary ?? "nil")
        XCTAssertNotNil(report.steps[0].errorText)
        XCTAssertNotNil(report.steps[0].suggestion)
        // 跳过阶段的耗时为 0
        XCTAssertEqual(report.steps[1].durationMs, 0)

        let reloaded = try XCTUnwrap(try sourceRepository.fetch(id: stored.id))
        XCTAssertEqual(reloaded.lastTestedAt, 33333)
        XCTAssertEqual(reloaded.lastTestOK, false)
        XCTAssertEqual(reloaded.lastError, report.errorSummary)
        XCTAssertEqual(reloaded.enabled, true)
        XCTAssertEqual(try BookRepository(writer: database.writer).count(), 0)
    }

    func testSourceTesterSuggestionForHTTPSource() async throws {
        // 绕过 L2 校验直接构造一个 http:// 记录（模拟旧数据/手工改库）：引擎在严格 HTTPS 模式下报 .atsBlocked 且不发请求
        var stored = try exampleSource()
        stored.searchURL = "http://books.example.com/api/search?q={{keyword}}"
        let tester = SourceTester(engine: makeEngine())
        let report = await tester.test(source: stored, keyword: "测试", now: 44444)

        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.failedStage, .search)
        XCTAssertEqual(report.requestCount, 0)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
        let first = report.steps[0]
        XCTAssertTrue(first.errorText?.contains("HTTPS") ?? false, first.errorText ?? "nil")
        XCTAssertTrue(first.suggestion?.contains("https") ?? false, first.suggestion ?? "nil")
    }

    // MARK: - 错误分类与重试

    func testEngineRetriesServerErrorsAndRecoversWithinRetryBudget() async throws {
        StubURLProtocol.registry.stubSequence(url: searchURL, [
            .html("err", status: 500),
            .html("err", status: 502),
            .json(try Fixture.text("api.json"))
        ])
        let source = try exampleSource(retries: 2)
        let results = try await makeEngine().search(source: source, keyword: "测试")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 3)
    }

    func testEngineDoesNotRetryForbiddenAndReportsAccessRestricted() async throws {
        StubURLProtocol.registry.stub(url: searchURL, .html("forbidden", status: 403))
        let source = try exampleSource(retries: 3)
        await expectNetworkFailure({
            try await self.makeEngine().search(source: source, keyword: "测试")
        }) { failure in
            XCTAssertEqual(failure.kind, .httpStatus(403))
            let text = AppError.network(failure).errorDescription ?? ""
            XCTAssertTrue(text.contains("访问受限"), text)
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
    }

    func testEngineReportsDecodingErrorWhenCharsetMismatches() async throws {
        let gbkBytes = try Fixture.data("gbk.html")
        StubURLProtocol.registry.stub(url: searchURL, .data(gbkBytes, status: 200, contentType: "text/html; charset=utf-8"))
        let source = try exampleSource() // charset = utf-8
        await expectAppError({
            try await self.makeEngine().search(source: source, keyword: "测试")
        }) { error in
            guard case let .decoding(message) = error else { return XCTFail("应为 decoding，实际 \(error)") }
            XCTAssertTrue(message.contains("charset"), message)
        }
    }

    func testEngineRetriesExhaustedReportsLastHTTPStatus() async throws {
        StubURLProtocol.registry.stub(url: searchURL, .html("boom", status: 503))
        let source = try exampleSource(retries: 1)
        await expectNetworkFailure({
            try await self.makeEngine().search(source: source, keyword: "测试")
        }) { failure in
            XCTAssertEqual(failure.kind, .httpStatus(503))
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 2)
    }

    func testEngineRespectsRequestBudgetAcrossRetries() async throws {
        StubURLProtocol.registry.stub(url: searchURL, .failure(URLError(.timedOut)))
        let source = try exampleSource(retries: 3)
        let budget = RequestBudget(limit: 2)
        do {
            _ = try await makeEngine().search(source: source, keyword: "测试", budget: budget)
            XCTFail("应抛出 RequestBudgetExceeded")
        } catch is RequestBudgetExceeded {
            // 第一次尝试 + 一次重试 = 2 次；第二次重试被预算拦下
        } catch {
            XCTFail("应抛 RequestBudgetExceeded，实际 \(error)")
        }
        XCTAssertEqual(budget.count, 2)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 2)
    }

    // MARK: - GBK 源端到端

    func testGBKSourceEncodesKeywordAndDecodesResponse() async throws {
        let gbkBytes = try Fixture.data("gbk.html")
        let gbkSearchURL = "https://gbk.example.com/search?q=%B2%E2%CA%D4"
        StubURLProtocol.registry.stub(url: gbkSearchURL, .data(gbkBytes, status: 200, contentType: "text/html"))

        let source = try makeGBKSource()
        let results = try await makeEngine().search(source: source, keyword: "测试")

        XCTAssertEqual(results.map(\.name), ["山海旧事", "长夜行舟"])
        XCTAssertEqual(results.map(\.author), ["顾北", "白露"])
        XCTAssertEqual(results.map(\.detailURL.absoluteString), [
            "https://gbk.example.com/b/1",
            "https://gbk.example.com/b/2"
        ])
        XCTAssertEqual(results.map(\.latestChapter), [nil, nil])
        // 关键词“测试”的 GBK 字节 B2 E2 CA D4 被百分号编码
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [gbkSearchURL])
    }
}
