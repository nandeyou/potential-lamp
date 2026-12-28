import XCTest
@testable import NovelKit

/// 阅读（Legado）书源备份适配（M6 增量）：
/// 覆盖单个 / 数组 / {"sources":[…]} 包装的识别与适配、CSS / JSONPath / 旧式单段选择器与 URL 属性默认值、
/// 搜索模板变量替换、正文 replaceRegex → v1 clean 的转换规则、逐条跳过原因，以及 v1 原生输入的回退。
final class LegadoSourceAdapterTests: XCTestCase {

    // MARK: - 夹具

    private func legadoSource(
        url: String = "https://books.example.com",
        name: String = "示例 Legado 书源",
        searchUrl: String = "https://books.example.com/search?q={{key}}"
    ) -> [String: Any] {
        [
            "bookSourceUrl": url,
            "bookSourceName": name,
            "enabled": true,
            "searchUrl": searchUrl,
            "header": "{\"User-Agent\":\"Legado/1.0\"}",
            "ruleSearch": [
                "bookList": "li.book",
                "name": "a.title@text",
                "author": "span.author@text",
                "bookUrl": "a@href",
                "lastChapter": "span.latest@text",
            ] as [String: Any],
            "ruleBookInfo": [
                "name": "h1@text",
                "author": "span.author@text",
                "intro": "div.intro@text",
                "coverUrl": "img.cover@src",
                "tocUrl": "",
            ] as [String: Any],
            "ruleToc": [
                "chapterList": "ul#toc li",
                "chapterName": "a@text",
                "chapterUrl": "a@href",
            ] as [String: Any],
            "ruleContent": [
                "content": "div#content@text",
                "replaceRegex": "##请收藏本站[^\\n]*\n##广告##替换文本\n##[0-9]+##",
            ] as [String: Any],
        ]
    }

    private func settingRule(
        _ source: [String: Any],
        rule: String,
        key: String,
        value: Any
    ) -> [String: Any] {
        var copy = source
        var rules = copy[rule] as? [String: Any] ?? [:]
        rules[key] = value
        copy[rule] = rules
        return copy
    }

    private func inspect(_ value: Any, existingIDs: Set<String> = []) throws -> SourceImportPreview {
        let data = try JSONSerialization.data(withJSONObject: value, options: [])
        return SourceArchive.inspect(data: data, existingIDs: existingIDs)
    }

    // MARK: - 单条适配

    func testSingleLegadoSourceIsAdaptedIntoV1Subset() throws {
        let preview = try inspect(legadoSource())

        XCTAssertEqual(preview.origin, .legado)
        XCTAssertTrue(preview.adaptedFromLegado)
        XCTAssertFalse(preview.isBatch)
        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertTrue(preview.skipped.isEmpty)
        XCTAssertEqual(preview.sources.count, 1)

        let document = try XCTUnwrap(preview.sources.first?.document)
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(document.id, "legado-books.example.com")
        XCTAssertEqual(document.name, "示例 Legado 书源")
        XCTAssertTrue(document.enabled)
        XCTAssertEqual(document.charset, .utf8)
        XCTAssertEqual(document.baseUrl, "https://books.example.com")
        XCTAssertEqual(document.searchUrl, "https://books.example.com/search?q={{keyword}}")
        XCTAssertEqual(document.headers["User-Agent"], "Legado/1.0")
        XCTAssertEqual(document.request?.timeoutSeconds, 15)
        XCTAssertFalse(document.usesXPath)

        // 搜索
        XCTAssertEqual(document.rules.search.list, .shorthand(engine: .css, expr: "li.book"))
        XCTAssertEqual(document.rules.search.name.extractors.first?.shorthandText, "css:a.title")
        XCTAssertEqual(document.rules.search.author.extractors.first?.shorthandText, "css:span.author")
        XCTAssertEqual(document.rules.search.latestChapter?.extractors.first?.shorthandText, "css:span.latest")
        let detailURL = document.rules.search.detailUrl
        XCTAssertEqual(detailURL.extractors.count, 1)
        XCTAssertEqual(detailURL.extractors.first?.engine, .css)
        XCTAssertEqual(detailURL.extractors.first?.expr, "a")
        if case let .object(object)? = detailURL.extractors.first {
            XCTAssertEqual(object.attr, "href")
        } else {
            XCTFail("搜索结果链接应为带 attr=href 的 css 提取器对象")
        }

        // 详情
        XCTAssertEqual(document.rules.detail.name.extractors.first?.shorthandText, "css:h1")
        XCTAssertEqual(document.rules.detail.author.extractors.first?.shorthandText, "css:span.author")
        XCTAssertEqual(document.rules.detail.intro.extractors.first?.shorthandText, "css:div.intro")
        XCTAssertEqual(document.rules.detail.tocUrl, .template("{{bookUrl}}"))
        let cover = document.rules.detail.coverUrl
        XCTAssertEqual(cover.extractors.count, 1)
        XCTAssertEqual(cover.extractors.first?.engine, .css)
        XCTAssertEqual(cover.extractors.first?.expr, "img.cover")
        if case let .object(object)? = cover.extractors.first {
            XCTAssertEqual(object.attr, "src")
        } else {
            XCTFail("封面链接应为带 attr=src 的 css 提取器对象")
        }

        // 目录
        XCTAssertEqual(document.rules.toc.list, .shorthand(engine: .css, expr: "ul#toc li"))
        XCTAssertEqual(document.rules.toc.name.extractors.first?.shorthandText, "css:a")
        let chapterURL = document.rules.toc.url
        XCTAssertEqual(chapterURL.extractors.first?.expr, "a")
        if case let .object(object)? = chapterURL.extractors.first {
            XCTAssertEqual(object.attr, "href")
        } else {
            XCTFail("章节链接应为带 attr=href 的 css 提取器对象")
        }

        // 正文与清理：只保留「替换为空」的条目，带替换文本的条目丢弃
        XCTAssertEqual(document.rules.content.text.extractors.first?.shorthandText, "css:div#content")
        XCTAssertEqual(document.rules.content.clean.count, 2)
        XCTAssertEqual(document.rules.content.clean[0].engine, .regex)
        XCTAssertEqual(document.rules.content.clean[0].expr, "请收藏本站[^\\n]*")
        XCTAssertEqual(document.rules.content.clean[1].engine, .regex)
        XCTAssertEqual(document.rules.content.clean[1].expr, "[0-9]+")
    }

    // MARK: - 数组：可转换的保留，不支持的逐条跳过

    func testLegadoArrayKeepsConvertibleSourcesAndSkipsUnsupportedOnes() throws {
        let jsSource = settingRule(
            legadoSource(name: "JS 源"),
            rule: "ruleSearch",
            key: "bookList",
            value: "@js:java.getElements('li')"
        )
        let postSource = legadoSource(
            name: "POST 源",
            searchUrl: "https://post.example.com/search,{\"method\":\"POST\",\"body\":\"kw={{key}}\"}"
        )
        let xpathSource = settingRule(
            legadoSource(url: "https://xpath.example.com", name: "XPath 源"),
            rule: "ruleToc",
            key: "chapterList",
            value: "@XPath://div[@id='toc']/a"
        )
        let combinedSource = settingRule(
            legadoSource(url: "https://combined.example.com", name: "组合 源"),
            rule: "ruleSearch",
            key: "bookList",
            value: "li.book && li.item"
        )

        let preview = try inspect([
            legadoSource(name: "来源 A"),
            legadoSource(url: "https://other.example.org", name: "来源 B"),
            jsSource,
            postSource,
            xpathSource,
            combinedSource,
        ])

        XCTAssertEqual(preview.origin, .legado)
        XCTAssertTrue(preview.isBatch)
        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertEqual(preview.sources.map { $0.document.id }, [
            "legado-books.example.com",
            "legado-other.example.org",
        ])
        XCTAssertEqual(preview.skipped.map { $0.index }, [2, 3, 4, 5])
        XCTAssertEqual(
            preview.skipped.map { $0.name },
            ["JS 源", "POST 源", "XPath 源", "组合 源"] as [String?]
        )
        XCTAssertTrue(preview.skipped[0].reason.contains("JavaScript"), preview.skipped[0].reason)
        XCTAssertTrue(preview.skipped[1].reason.contains("POST"), preview.skipped[1].reason)
        XCTAssertTrue(preview.skipped[2].reason.contains("XPath"), preview.skipped[2].reason)
        XCTAssertTrue(preview.skipped[3].reason.contains("组合"), preview.skipped[3].reason)
    }

    // MARK: - JSONPath 与搜索模板变量

    func testLegadoJSONPathRulesAndSearchTemplateVariablesAreMapped() throws {
        var source = legadoSource(searchUrl: "{{baseUrl}}/api/search?kw={{searchKey}}&p={{page}}")
        source = settingRule(source, rule: "ruleSearch", key: "bookList", value: "@json:$.data.list")
        source = settingRule(source, rule: "ruleSearch", key: "name", value: "$.name")
        source = settingRule(source, rule: "ruleSearch", key: "author", value: "$.author")
        source = settingRule(source, rule: "ruleSearch", key: "bookUrl", value: "$.url")
        source = settingRule(source, rule: "ruleSearch", key: "lastChapter", value: "$.latest")
        source = settingRule(source, rule: "ruleContent", key: "content", value: "$.content")

        let preview = try inspect(source)
        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertTrue(preview.skipped.isEmpty)
        let document = try XCTUnwrap(preview.sources.first?.document)

        XCTAssertEqual(document.searchUrl, "https://books.example.com/api/search?kw={{keyword}}&p=1")
        XCTAssertEqual(document.rules.search.list.shorthandText, "jsonpath:$.data.list")
        XCTAssertEqual(document.rules.search.name.extractors.first?.shorthandText, "jsonpath:$.name")
        XCTAssertEqual(document.rules.search.author.extractors.first?.shorthandText, "jsonpath:$.author")
        XCTAssertEqual(document.rules.search.detailUrl.extractors.first?.shorthandText, "jsonpath:$.url")
        XCTAssertEqual(document.rules.search.latestChapter?.extractors.first?.shorthandText, "jsonpath:$.latest")
        XCTAssertEqual(document.rules.content.text.extractors.first?.shorthandText, "jsonpath:$.content")
    }

    // MARK: - 旧式单段选择器（class. / id. / tag.）

    func testLegacyClassIDTagShorthandSelectorsAreTranslated() throws {
        var source = legadoSource()
        source = settingRule(source, rule: "ruleSearch", key: "bookList", value: "class.book-item")
        source = settingRule(source, rule: "ruleSearch", key: "name", value: "class.book-title@text")
        source = settingRule(source, rule: "ruleToc", key: "chapterList", value: "id.chapter-list")
        source = settingRule(source, rule: "ruleContent", key: "content", value: "tag.div@text")

        let preview = try inspect(source)
        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertTrue(preview.skipped.isEmpty)
        let document = try XCTUnwrap(preview.sources.first?.document)

        XCTAssertEqual(document.rules.search.list.shorthandText, "css:.book-item")
        XCTAssertEqual(document.rules.search.name.extractors.first?.shorthandText, "css:.book-title")
        XCTAssertEqual(document.rules.toc.list.shorthandText, "css:#chapter-list")
        XCTAssertEqual(document.rules.content.text.extractors.first?.shorthandText, "css:div")
    }

    // MARK: - 全部跳过与包装对象

    func testAllSkippedLegadoInputBecomesInvalidWithSummaryIssue() throws {
        let jsSource = settingRule(
            legadoSource(name: "只有 JS"),
            rule: "ruleSearch",
            key: "bookList",
            value: "@js:result"
        )
        let preview = try inspect([jsSource])

        XCTAssertEqual(preview.origin, .legado)
        XCTAssertFalse(preview.isValid)
        XCTAssertEqual(preview.issues.count, 1)
        XCTAssertTrue(preview.issues[0].message.contains("没有可导入的书源"), preview.issues[0].message)
        XCTAssertEqual(preview.sources.count, 0)
        XCTAssertEqual(preview.skipped.count, 1)
        XCTAssertEqual(preview.skipped[0].index, 0)
        XCTAssertEqual(preview.skipped[0].name, "只有 JS")
    }

    func testLegadoWrapperObjectWithSourcesArrayIsAdapted() throws {
        let preview = try inspect(["sources": [legadoSource()]])

        XCTAssertTrue(preview.adaptedFromLegado)
        XCTAssertTrue(preview.isBatch)
        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertEqual(preview.sources.count, 1)
        XCTAssertEqual(preview.sources.first?.document.id, "legado-books.example.com")
    }

    // MARK: - id 去重、http / 登录态跳过

    func testTwoLegadoSourcesOnSameHostGetDistinctDeterministicIDs() throws {
        let preview = try inspect([
            legadoSource(name: "同域 A"),
            legadoSource(name: "同域 B"),
        ])

        XCTAssertTrue(preview.isValid, "\(preview.issues)")
        XCTAssertTrue(preview.skipped.isEmpty)
        XCTAssertEqual(preview.sources.map { $0.document.id }, [
            "legado-books.example.com",
            "legado-books.example.com-2",
        ])
    }

    func testHTTPOnlySiteAndCredentialHeaderAreSkipped() throws {
        let httpSource = legadoSource(url: "http://insecure.example.com", name: "HTTP 源")
        var cookieSource = legadoSource(url: "https://cookie.example.com", name: "Cookie 源")
        cookieSource["header"] = "{\"Cookie\":\"sid=1\"}"

        let preview = try inspect([httpSource, cookieSource])

        XCTAssertEqual(preview.origin, .legado)
        XCTAssertFalse(preview.isValid)
        XCTAssertEqual(preview.sources.count, 0)
        XCTAssertEqual(preview.skipped.map { $0.index }, [0, 1])
        XCTAssertTrue(preview.skipped[0].reason.contains("HTTPS"), preview.skipped[0].reason)
        XCTAssertTrue(preview.skipped[1].reason.contains("Cookie"), preview.skipped[1].reason)
    }

    // MARK: - v1 原生输入回退

    func testNativeV1InputsKeepOriginalOriginAndEmptySkipped() throws {
        let single = SourceArchive.inspect(jsonText: try SourceTestSupport.exampleJSON())
        XCTAssertEqual(single.origin, .novelReader)
        XCTAssertFalse(single.adaptedFromLegado)
        XCTAssertTrue(single.skipped.isEmpty)
        XCTAssertTrue(single.isValid, "\(single.issues)")

        var batchObject: [String: Any] = [
            "format": "novelreader.sources",
            "version": 1,
            "exportedAt": "2026-12-28T00:00:00Z",
        ]
        batchObject["sources"] = [try SourceTestSupport.exampleDictionary()]
        let json = try SourceTestSupport.jsonString(batchObject)
        let batch = SourceArchive.inspect(jsonText: json)
        XCTAssertEqual(batch.origin, .novelReader)
        XCTAssertTrue(batch.isBatch)
        XCTAssertTrue(batch.skipped.isEmpty)
        XCTAssertTrue(batch.isValid, "\(batch.issues)")
        XCTAssertEqual(batch.sources.count, 1)
    }
}
