import XCTest
@testable import NovelKit

/// URL 模板渲染、关键词编码、协议白名单与 queryCharset 缺省推导（设计方案 3.2 / M2 验收）。
final class URLTemplateTests: XCTestCase {

    // MARK: - 关键词编码

    func testUTF8KeywordIsPercentEncodedPerRFC3986() {
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("测试", charset: .utf8), "%E6%B5%8B%E8%AF%95")
        // 空格编码为 %20（不是 +），加号本身被编码为 %2B
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("a b+c", charset: .utf8), "a%20b%2Bc")
        // 未保留字符原样保留
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("Az09-._~", charset: .utf8), "Az09-._~")
        // 斜杠、问号、& 等保留字符一律编码
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("a/b?c&d=e", charset: .utf8), "a%2Fb%3Fc%26d%3De")
    }

    func testGBKKeywordUsesGBKBytesThenPercentEncodes() {
        // “测试”的 GBK 字节：B2 E2 CA D4
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("测试", charset: .gbk), "%B2%E2%CA%D4")
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("测试", charset: .gb18030), "%B2%E2%CA%D4")
        // GBK 站点搜索词里的空格仍是 %20
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("山海 旧事", charset: .gbk), "%C9%BD%BA%A3%20%BE%C9%CA%C2")
    }

    func testGB18030KeywordSupportsFourByteSequences() {
        // U+20000 在 GB18030 中为 4 字节：95 32 82 36；其中 ASCII 数字 2、6 属于 RFC 3986 未保留字符，不转义
        XCTAssertEqual(URLTemplateRenderer.encodeKeyword("\u{20000}", charset: .gb18030), "%952%826")
    }

    func testDefaultQueryCharsetFollowsCharsetWhenOmitted() {
        XCTAssertEqual(ResolvedSource.defaultQueryCharset(for: .gbk), .gbk)
        XCTAssertEqual(ResolvedSource.defaultQueryCharset(for: .gb18030), .gb18030)
        XCTAssertEqual(ResolvedSource.defaultQueryCharset(for: .utf8), .utf8)
        XCTAssertEqual(ResolvedSource.defaultQueryCharset(for: .auto), .utf8)
    }

    // MARK: - 模板渲染

    func testRenderReplacesAllAllowedVariables() throws {
        let keyword = URLTemplateRenderer.encodeKeyword("测试", charset: .utf8)
        let rendered = try URLTemplateRenderer.render(
            "https://books.example.com/api/search?q={{keyword}}&page=1",
            variables: ["keyword": keyword]
        )
        XCTAssertEqual(rendered, "https://books.example.com/api/search?q=%E6%B5%8B%E8%AF%95&page=1")

        // 无变量模板原样返回
        XCTAssertEqual(
            try URLTemplateRenderer.render("https://books.example.com/toc", variables: [:]),
            "https://books.example.com/toc"
        )
        // 同一变量可出现多次
        XCTAssertEqual(
            try URLTemplateRenderer.render("{{bookUrl}}/a?from={{bookUrl}}", variables: ["bookUrl": "https://x.com/b/1"]),
            "https://x.com/b/1/a?from=https://x.com/b/1"
        )
    }

    func testRenderRejectsUnknownVariable() {
        assertAppError(try URLTemplateRenderer.render("https://x.com/?q={{bookUrl}}", variables: ["keyword": "a"])) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("未知变量"), message)
            XCTAssertTrue(message.contains("{{bookUrl}}"), message)
        }
    }

    func testRenderRejectsUnclosedOrResidualBraces() {
        assertAppError(try URLTemplateRenderer.render("https://x.com/?q={{keyword", variables: ["keyword": "a"])) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("}}"), message)
        }
        // 字面花括号必须写成 %7B / %7D
        assertAppError(try URLTemplateRenderer.render("https://x.com/{id}", variables: [:])) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("%7B"), message)
        }
        // 替换值本身带花括号也会被残留检查拦下
        assertAppError(try URLTemplateRenderer.render("{{bookUrl}}", variables: ["bookUrl": "https://x.com/{a}"])) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }
    }

    // MARK: - URL 解析与协议白名单

    func testResolveHandlesAbsoluteRootRelativeAndDotSegments() throws {
        let base = URL(string: "https://books.example.com/search?q=1")!

        XCTAssertEqual(
            try URLResolver.resolve("https://other.example.org/book/9", relativeTo: base).absoluteString,
            "https://other.example.org/book/9"
        )
        XCTAssertEqual(
            try URLResolver.resolve("/book/1001", relativeTo: base).absoluteString,
            "https://books.example.com/book/1001"
        )
        XCTAssertEqual(
            try URLResolver.resolve("book/2", relativeTo: base).absoluteString,
            "https://books.example.com/book/2"
        )

        let detail = URL(string: "https://books.example.com/book/1001")!
        XCTAssertEqual(
            try URLResolver.resolve("../covers/1001.jpg", relativeTo: detail).absoluteString,
            "https://books.example.com/covers/1001.jpg"
        )
        XCTAssertEqual(
            try URLResolver.resolve("1001/3.html", relativeTo: detail).absoluteString,
            "https://books.example.com/book/1001/3.html"
        )
        // 协议相对地址继承基准协议
        XCTAssertEqual(
            try URLResolver.resolve("//cdn.example.com/c.jpg", relativeTo: detail).absoluteString,
            "https://cdn.example.com/c.jpg"
        )
        // 首尾空白被忽略
        XCTAssertEqual(
            try URLResolver.resolve("  /book/1001  ", relativeTo: base).absoluteString,
            "https://books.example.com/book/1001"
        )
    }

    func testResolveRejectsNonHTTPAndMalformedURLs() {
        let base = URL(string: "https://books.example.com/")!
        let rejected = [
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<h1>x</h1>",
            "ftp://books.example.com/a",
            "mailto:someone@example.com",
            "https:///no-host",
            ""
        ]
        for raw in rejected {
            assertAppError(try URLResolver.resolve(raw, relativeTo: base)) { error in
                guard case .parsing = error else { return XCTFail("\(raw) 应为 parsing，实际 \(error)") }
            }
        }
        // 没有基准地址时相对地址无法变成绝对 URL
        XCTAssertThrowsError(try URLResolver.resolve("/book/1001", relativeTo: nil))
    }

    // MARK: - ResolvedSource

    func testResolvedSourceDerivesRuntimeFieldsFromRecord() throws {
        var object = try SourceTestSupport.exampleDictionary()
        object["charset"] = "gbk"
        object.removeValue(forKey: "queryCharset")
        let text = try SourceTestSupport.jsonString(object)
        let record = try SourceNormalizer.prepare(jsonText: text, now: 1000)
        let resolved = try ResolvedSource(record)

        XCTAssertEqual(resolved.id, "example-public")
        XCTAssertEqual(resolved.charset, .gbk)
        // 缺省 queryCharset：charset 为 gbk → 沿用 gbk
        XCTAssertEqual(resolved.queryCharset, .gbk)
        XCTAssertEqual(resolved.baseURLString, "https://books.example.com")
        XCTAssertEqual(resolved.headers["Accept"], "application/json, text/html;q=0.9, */*;q=0.5")
        XCTAssertEqual(resolved.request.minIntervalMs, 800)
        XCTAssertEqual(resolved.request.timeoutSeconds, 15)
        XCTAssertEqual(resolved.request.userAgent, "NovelReader/1.0 (personal reader)")
        XCTAssertEqual(resolved.rules.content.url, URLField.template("{{chapterUrl}}"))
        XCTAssertEqual(resolved.rules.toc.list, Extractor.shorthand(engine: .css, expr: "#toc li.chapter"))
    }
}
