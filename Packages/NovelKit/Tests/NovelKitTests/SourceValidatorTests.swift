import XCTest
@testable import NovelKit

/// 书源夹具与测试辅助（同时供 SourceValidatorTests / SourceNormalizerTests / SourceArchiveTests 使用）。
enum SourceTestSupport {

    static func fixtureURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Sources/book-source.example.json")
    }

    /// 示例书源文本（与 `docs/schema/book-source.example.json` 逐字节一致）。
    static func exampleJSON() throws -> String {
        try String(contentsOf: fixtureURL(), encoding: .utf8)
    }

    static func exampleDictionary() throws -> [String: Any] {
        let data = try Data(contentsOf: fixtureURL())
        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        guard let object = parsed as? [String: Any] else {
            throw NSError(domain: "SourceTestSupport", code: 1, userInfo: [NSLocalizedDescriptionKey: "夹具顶层不是 JSON 对象"])
        }
        return object
    }

    static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "SourceTestSupport", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法编码为 UTF-8"])
        }
        return text
    }

    /// 取出 `rules[section]` 的副本。
    static func ruleSection(_ object: [String: Any], _ section: String) -> [String: Any] {
        let rules = object["rules"] as? [String: Any] ?? [:]
        return rules[section] as? [String: Any] ?? [:]
    }

    /// 改写 `rules[section][key]`；`value == nil` 时删除该键。
    static func setRule(_ object: inout [String: Any], _ section: String, _ key: String, _ value: Any?) {
        var rules = object["rules"] as? [String: Any] ?? [:]
        var sectionObject = rules[section] as? [String: Any] ?? [:]
        if let value {
            sectionObject[key] = value
        } else {
            sectionObject.removeValue(forKey: key)
        }
        rules[section] = sectionObject
        object["rules"] = rules
    }
}

/// 书源校验器验收（M1 批次 3）。
/// 覆盖：示例夹具通过并正确解码；L1 结构校验（必填 / 未知字段 / 类型 / 枚举 / 长度 / 范围 / HTTP 头 / clean 约束）；
/// L2 语义校验（引擎选项匹配、flags 不重复、regex 可编译、请求头黑名单、URL 模板变量白名单、严格 HTTPS、xpath 标记）。
final class SourceValidatorTests: XCTestCase {

    // MARK: - 辅助

    private func assertRejected(
        _ label: String,
        pointer expectedPointer: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ mutate: (inout [String: Any]) -> Void
    ) {
        var object: [String: Any]
        do {
            object = try SourceTestSupport.exampleDictionary()
        } catch {
            XCTFail("\(label): 读取夹具失败 \(error)", file: file, line: line)
            return
        }
        mutate(&object)
        let text: String
        do {
            text = try SourceTestSupport.jsonString(object)
        } catch {
            XCTFail("\(label): 构造 JSON 失败 \(error)", file: file, line: line)
            return
        }
        XCTAssertThrowsError(try SourceValidator.validate(jsonText: text), label, file: file, line: line) { error in
            assertValidationError(error, pointer: expectedPointer, file: file, line: line)
        }
    }

    private func validateMutated(
        policy: SourceValidationPolicy = .strictHTTPS,
        _ mutate: (inout [String: Any]) -> Void
    ) throws -> BookSourceDocument {
        var object = try SourceTestSupport.exampleDictionary()
        mutate(&object)
        let text = try SourceTestSupport.jsonString(object)
        return try SourceValidator.validate(jsonText: text, policy: policy)
    }

    // MARK: - 1. 示例夹具通过并正确解码

    func testExampleFixturePassesAndDecodesAllFields() throws {
        let text = try SourceTestSupport.exampleJSON()
        let document = try SourceValidator.validate(jsonText: text)

        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(document.id, "example-public")
        XCTAssertEqual(document.name, "示例公开书源（占位，仅演示格式）")
        XCTAssertTrue(document.enabled)
        XCTAssertEqual(document.charset, .utf8)
        XCTAssertEqual(document.queryCharset, .utf8)
        XCTAssertEqual(document.baseUrl, "https://books.example.com")
        XCTAssertEqual(document.searchUrl, "https://books.example.com/api/search?q={{keyword}}")
        XCTAssertEqual(document.headers, ["Accept": "application/json, text/html;q=0.9, */*;q=0.5"])
        XCTAssertEqual(
            document.request,
            SourceRequest(
                timeoutSeconds: 15,
                retries: 1,
                minIntervalMs: 800,
                userAgent: "NovelReader/1.0 (personal reader)"
            )
        )
        XCTAssertFalse(document.usesXPath)

        let search = document.rules.search
        XCTAssertEqual(search.list, .shorthand(engine: .jsonpath, expr: "$.data.items[*]"))
        XCTAssertEqual(search.name, .single(.shorthand(engine: .jsonpath, expr: "$.title")))
        XCTAssertEqual(search.author, .single(.shorthand(engine: .jsonpath, expr: "$.author")))
        XCTAssertEqual(search.detailUrl, .extractor(.shorthand(engine: .jsonpath, expr: "$.url")))
        XCTAssertEqual(search.latestChapter, .single(.shorthand(engine: .jsonpath, expr: "$.latestChapter")))

        let detail = document.rules.detail
        XCTAssertEqual(detail.name, .single(.shorthand(engine: .css, expr: "h1.book-title")))
        XCTAssertEqual(detail.author, .single(.shorthand(engine: .css, expr: ".book-meta .author")))
        XCTAssertEqual(detail.intro, .single(.shorthand(engine: .css, expr: ".book-intro")))
        XCTAssertEqual(
            detail.coverUrl,
            .extractor(.object(ExtractorObject(engine: .css, expr: "img.book-cover", attr: "src", group: nil, flags: nil)))
        )
        XCTAssertEqual(detail.tocUrl, .template("{{bookUrl}}"))

        let toc = document.rules.toc
        XCTAssertEqual(toc.list, .shorthand(engine: .css, expr: "#toc li.chapter"))
        XCTAssertEqual(toc.name, .single(.shorthand(engine: .css, expr: "a")))
        XCTAssertEqual(
            toc.url,
            .extractor(.object(ExtractorObject(engine: .css, expr: "a", attr: "href", group: nil, flags: nil)))
        )

        let content = document.rules.content
        XCTAssertEqual(content.url, .template("{{chapterUrl}}"))
        XCTAssertEqual(
            content.clean,
            [
                CleanRule(engine: .css, expr: "aside.ad, div.ad, script, style", flags: nil),
                CleanRule(engine: .regex, expr: "请收藏本站[^\\n]*", flags: "i"),
            ]
        )
        XCTAssertEqual(content.text, .single(.shorthand(engine: .css, expr: "#chapter-content")))

        // 文本入口与数据入口结果一致
        let data = try Data(contentsOf: SourceTestSupport.fixtureURL())
        XCTAssertEqual(try SourceValidator.validate(data: data), document)
    }

    // MARK: - 2. 可选字段可省略；必填字段缺失被拒

    func testOptionalFieldsMayBeOmittedAndRequiredFieldsAreEnforced() throws {
        // 省略 queryCharset、request 整个对象、latestChapter、content.url → 通过
        let minimal = try validateMutated { object in
            object.removeValue(forKey: "queryCharset")
            object.removeValue(forKey: "request")
            SourceTestSupport.setRule(&object, "search", "latestChapter", nil)
            SourceTestSupport.setRule(&object, "content", "url", nil)
        }
        XCTAssertNil(minimal.queryCharset)
        XCTAssertNil(minimal.request, "校验层不补缺省值（由 SourceNormalizer 负责）")
        XCTAssertNil(minimal.rules.search.latestChapter)
        XCTAssertNil(minimal.rules.content.url)

        // 省略部分 request 字段 → 解码时按 SourceRequestDefaults 补齐
        let partialRequest = try validateMutated { object in
            object["request"] = ["retries": 0, "userAgent": "UA"]
        }
        XCTAssertEqual(
            partialRequest.request,
            SourceRequest(timeoutSeconds: 15, retries: 0, minIntervalMs: 1000, userAgent: "UA")
        )

        // 空 headers 对象合法；Content-Type 等普通头合法；headers 中的 User-Agent 合法
        let headers = try validateMutated { object in
            object["headers"] = ["User-Agent": "UA", "Accept-Language": "zh-CN"]
        }
        XCTAssertEqual(headers.headers["User-Agent"], "UA")

        // 必填缺失
        assertRejected("缺 schemaVersion", pointer: "/schemaVersion") { $0.removeValue(forKey: "schemaVersion") }
        assertRejected("缺 id", pointer: "/id") { $0.removeValue(forKey: "id") }
        assertRejected("缺 name", pointer: "/name") { $0.removeValue(forKey: "name") }
        assertRejected("缺 enabled", pointer: "/enabled") { $0.removeValue(forKey: "enabled") }
        assertRejected("缺 charset", pointer: "/charset") { $0.removeValue(forKey: "charset") }
        assertRejected("缺 baseUrl", pointer: "/baseUrl") { $0.removeValue(forKey: "baseUrl") }
        assertRejected("缺 searchUrl", pointer: "/searchUrl") { $0.removeValue(forKey: "searchUrl") }
        assertRejected("缺 headers", pointer: "/headers") { $0.removeValue(forKey: "headers") }
        assertRejected("缺 rules", pointer: "/rules") { $0.removeValue(forKey: "rules") }
        assertRejected("缺 rules.search", pointer: "/rules/search") { object in
            var rules = object["rules"] as? [String: Any] ?? [:]
            rules.removeValue(forKey: "search")
            object["rules"] = rules
        }
        assertRejected("缺 detail.intro", pointer: "/rules/detail/intro") { object in
            SourceTestSupport.setRule(&object, "detail", "intro", nil)
        }
        assertRejected("缺 detail.coverUrl", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", nil)
        }
        assertRejected("缺 toc.url", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", nil)
        }
        assertRejected("缺 content.clean", pointer: "/rules/content/clean") { object in
            SourceTestSupport.setRule(&object, "content", "clean", nil)
        }
        assertRejected("缺 content.text", pointer: "/rules/content/text") { object in
            SourceTestSupport.setRule(&object, "content", "text", nil)
        }
        assertRejected("缺 search.list", pointer: "/rules/search/list") { object in
            SourceTestSupport.setRule(&object, "search", "list", nil)
        }
    }

    // MARK: - 3. L1：未知字段、类型、枚举、长度、范围

    func testL1RejectsUnknownFieldsWrongTypesAndOutOfRangeValues() throws {
        // 未知字段（additionalProperties:false）
        assertRejected("顶层未知字段", pointer: "/foo") { $0["foo"] = 1 }
        assertRejected("request 未知字段", pointer: "/request/proxy") { object in
            var request = object["request"] as? [String: Any] ?? [:]
            request["proxy"] = "http://127.0.0.1:8080"
            object["request"] = request
        }
        assertRejected("rules 未知段", pointer: "/rules/extra") { object in
            var rules = object["rules"] as? [String: Any] ?? [:]
            rules["extra"] = [:]
            object["rules"] = rules
        }
        assertRejected("content 未知字段", pointer: "/rules/content/paragraphs") { object in
            SourceTestSupport.setRule(&object, "content", "paragraphs", "css:p")
        }
        assertRejected("search 未知字段", pointer: "/rules/search/isbn") { object in
            SourceTestSupport.setRule(&object, "search", "isbn", "jsonpath:$.isbn")
        }
        assertRejected("对象提取器未知字段", pointer: "/rules/detail/coverUrl/alt") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", ["engine": "css", "expr": "img", "alt": "cover"])
        }
        assertRejected("清理对象未知字段", pointer: "/rules/content/clean/0/attr") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "css", "expr": "aside", "attr": "x"]])
        }

        // 类型与枚举
        assertRejected("schemaVersion 2", pointer: "/schemaVersion") { $0["schemaVersion"] = 2 }
        assertRejected("schemaVersion 为字符串", pointer: "/schemaVersion") { $0["schemaVersion"] = "1" }
        assertRejected("schemaVersion 为小数", pointer: "/schemaVersion") { $0["schemaVersion"] = 1.5 }
        assertRejected("id 含大写与空格", pointer: "/id") { $0["id"] = "Bad ID" }
        assertRejected("id 只有 1 位", pointer: "/id") { $0["id"] = "a" }
        assertRejected("id 以下划线开头", pointer: "/id") { $0["id"] = "_abc" }
        assertRejected("id 超长", pointer: "/id") { $0["id"] = String(repeating: "a", count: 65) }
        assertRejected("name 为空", pointer: "/name") { $0["name"] = "" }
        assertRejected("name 超长", pointer: "/name") { $0["name"] = String(repeating: "书", count: 81) }
        assertRejected("enabled 为字符串", pointer: "/enabled") { $0["enabled"] = "true" }
        assertRejected("enabled 为数字", pointer: "/enabled") { $0["enabled"] = 1 }
        assertRejected("charset 非法", pointer: "/charset") { $0["charset"] = "big5" }
        assertRejected("charset 自动应为小写", pointer: "/charset") { $0["charset"] = "UTF-8" }
        assertRejected("queryCharset 不能为 auto", pointer: "/queryCharset") { $0["queryCharset"] = "auto" }
        assertRejected("queryCharset 为 null", pointer: "/queryCharset") { $0["queryCharset"] = NSNull() }

        // URL 形态
        assertRejected("baseUrl 非 http(s)", pointer: "/baseUrl") { $0["baseUrl"] = "ftp://books.example.com" }
        assertRejected("baseUrl 含空格", pointer: "/baseUrl") { $0["baseUrl"] = "https://books.example.com/a b" }
        assertRejected("searchUrl 相对地址", pointer: "/searchUrl") { $0["searchUrl"] = "/search?q={{keyword}}" }
        assertRejected("searchUrl 非字符串", pointer: "/searchUrl") { $0["searchUrl"] = 123 }

        // request 范围与整数约束
        assertRejected("timeoutSeconds 非整数", pointer: "/request/timeoutSeconds") { object in
            var request = object["request"] as? [String: Any] ?? [:]
            request["timeoutSeconds"] = 15.5
            object["request"] = request
        }
        assertRejected("timeoutSeconds 过小", pointer: "/request/timeoutSeconds") { object in
            var request = object["request"] as? [String: Any] ?? [:]
            request["timeoutSeconds"] = 4
            object["request"] = request
        }
        assertRejected("timeoutSeconds 过大", pointer: "/request/timeoutSeconds") { object in
            var request = object["request"] as? [String: Any] ?? [:]
            request["timeoutSeconds"] = 61
            object["request"] = request
        }
        assertRejected("retries 为布尔", pointer: "/request/retries") { object in
            object["request"] = ["retries": true]
        }
        assertRejected("retries 过大", pointer: "/request/retries") { object in
            object["request"] = ["retries": 4]
        }
        assertRejected("retries 为负", pointer: "/request/retries") { object in
            object["request"] = ["retries": -1]
        }
        assertRejected("minIntervalMs 过大", pointer: "/request/minIntervalMs") { object in
            object["request"] = ["minIntervalMs": 10_001]
        }
        assertRejected("minIntervalMs 为负", pointer: "/request/minIntervalMs") { object in
            object["request"] = ["minIntervalMs": -1]
        }
        assertRejected("userAgent 为空", pointer: "/request/userAgent") { object in
            object["request"] = ["userAgent": ""]
        }
        assertRejected("userAgent 含换行", pointer: "/request/userAgent") { object in
            object["request"] = ["userAgent": "UA\r\nX-Injected: 1"]
        }
        assertRejected("userAgent 超长", pointer: "/request/userAgent") { object in
            object["request"] = ["userAgent": String(repeating: "u", count: 513)]
        }
        assertRejected("request 不是对象", pointer: "/request") { $0["request"] = "fast" }

        // headers
        assertRejected("头值含 CRLF", pointer: "/headers/X-Test") { $0["headers"] = ["X-Test": "a\r\nb"] }
        assertRejected("头名含空格", pointer: "/headers/X Test") { $0["headers"] = ["X Test": "v"] }
        assertRejected("头值非字符串", pointer: "/headers/X-Num") { $0["headers"] = ["X-Num": 5] }
        assertRejected("头值超长", pointer: "/headers/Accept") { $0["headers"] = ["Accept": String(repeating: "a", count: 2049)] }
        assertRejected("headers 超 20 个", pointer: "/headers") { object in
            var headers: [String: Any] = [:]
            for index in 0..<21 { headers["X-H\(index)"] = "v" }
            object["headers"] = headers
        }
        assertRejected("headers 不是对象", pointer: "/headers") { $0["headers"] = [] }

        // 提取器 / 管道 / clean 的结构约束
        assertRejected("提取器简写缺少前缀", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", "h1.title")
        }
        assertRejected("提取器简写缺表达式", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", "css:")
        }
        assertRejected("提取器简写超长", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", "css:" + String(repeating: "a", count: 1024))
        }
        assertRejected("提取器对象缺 expr", pointer: "/rules/search/name/expr") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "css"])
        }
        assertRejected("未知引擎 jq", pointer: "/rules/search/name/engine") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "jq", "expr": ".title"])
        }
        assertRejected("list 不允许管道数组", pointer: "/rules/search/list") { object in
            SourceTestSupport.setRule(&object, "search", "list", ["css:li"])
        }
        assertRejected("空管道", pointer: "/rules/toc/name") { object in
            SourceTestSupport.setRule(&object, "toc", "name", [Any]())
        }
        assertRejected("管道超过 6 个", pointer: "/rules/toc/name") { object in
            SourceTestSupport.setRule(&object, "toc", "name", Array(repeating: "css:a", count: 7))
        }
        assertRejected("管道第 2 项非法", pointer: "/rules/toc/name/1") { object in
            SourceTestSupport.setRule(&object, "toc", "name", ["css:a", "no-prefix"])
        }
        assertRejected("字段类型错误（数字）", pointer: "/rules/toc/name") { object in
            SourceTestSupport.setRule(&object, "toc", "name", 5)
        }
        assertRejected("URL 字段类型错误（数字）", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", 5)
        }
        assertRejected("clean 不是数组", pointer: "/rules/content/clean") { object in
            SourceTestSupport.setRule(&object, "content", "clean", "css:aside")
        }
        assertRejected("clean 含 jsonpath 简写", pointer: "/rules/content/clean/0") { object in
            SourceTestSupport.setRule(&object, "content", "clean", ["jsonpath:$.ad"])
        }
        assertRejected("clean 对象含 jsonpath 引擎", pointer: "/rules/content/clean/0/engine") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "jsonpath", "expr": "$.ad"]])
        }
        assertRejected("clean 超过 30 条", pointer: "/rules/content/clean") { object in
            SourceTestSupport.setRule(&object, "content", "clean", Array(repeating: "css:aside", count: 31))
        }
        assertRejected("clean 对象缺 expr", pointer: "/rules/content/clean/0/expr") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "regex"]])
        }
        assertRejected("规则段不是对象", pointer: "/rules/toc") { object in
            var rules = object["rules"] as? [String: Any] ?? [:]
            rules["toc"] = "css:#toc"
            object["rules"] = rules
        }
    }

    // MARK: - 4. JSON 语法与顶层结构

    func testInvalidJSONAndNonObjectRootAreRejected() {
        for text in ["", "{", "{\"a\":}", "null", "[]", "\"source\"", "123"] {
            XCTAssertThrowsError(try SourceValidator.validate(jsonText: text), "输入：\(text)") { error in
                guard case let AppError.validation(pointer, message) = error else {
                    XCTFail("期望 AppError.validation，实际：\(error)")
                    return
                }
                XCTAssertEqual(pointer, "", "输入：\(text)")
                XCTAssertFalse(message.isEmpty)
            }
        }
    }

    // MARK: - 5. L2：引擎选项匹配、flags、正则可编译

    func testL2EngineOptionMismatchFlagsAndRegexCompilation() throws {
        // 合法组合：css + attr；regex + group + flags（覆盖全部四个标志）；css 管道；regex 管道
        let valid = try validateMutated { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "(a)(b)", "group": 1, "flags": "imsx"])
            SourceTestSupport.setRule(&object, "toc", "name", ["css:h3", ["engine": "regex", "expr": "第(\\d+)章", "group": 1]])
            SourceTestSupport.setRule(&object, "content", "clean", [
                ["engine": "regex", "expr": "广告", "flags": "im"],
                "regex:\\s+",
                "css:aside",
            ])
        }
        XCTAssertEqual(valid.rules.search.name, .single(.object(ExtractorObject(engine: .regex, expr: "(a)(b)", attr: nil, group: 1, flags: "imsx"))))
        XCTAssertEqual(valid.rules.toc.name.extractors.count, 2)
        XCTAssertEqual(valid.rules.content.clean[0], CleanRule(engine: .regex, expr: "广告", flags: "im"))
        XCTAssertEqual(valid.rules.content.clean[1], CleanRule(engine: .regex, expr: "\\s+", flags: nil))
        XCTAssertEqual(valid.rules.content.clean[2], CleanRule(engine: .css, expr: "aside", flags: nil))

        // 选项与引擎不匹配
        assertRejected("regex 带 attr", pointer: "/rules/search/name/attr") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "x", "attr": "href"])
        }
        assertRejected("css 带 group", pointer: "/rules/search/name/group") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "css", "expr": "h1", "group": 1])
        }
        assertRejected("css 带 flags", pointer: "/rules/search/name/flags") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "css", "expr": "h1", "flags": "i"])
        }
        assertRejected("jsonpath 带 group", pointer: "/rules/search/name/group") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "jsonpath", "expr": "$.a", "group": 0])
        }
        assertRejected("点号前导识别错", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", "nope")
        }

        // flags 字符集与重复
        assertRejected("flags 含非法字符", pointer: "/rules/search/name/flags") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "a", "flags": "ig"])
        }
        assertRejected("flags 重复", pointer: "/rules/search/name/flags") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "a", "flags": "ii"])
        }
        assertRejected("flags 非字符串", pointer: "/rules/search/name/flags") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "a", "flags": 1])
        }
        assertRejected("group 越界", pointer: "/rules/search/name/group") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "(a)", "group": 10])
        }
        assertRejected("group 为负", pointer: "/rules/search/name/group") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "(a)", "group": -1])
        }
        assertRejected("attr 非法名称", pointer: "/rules/detail/coverUrl/attr") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", ["engine": "css", "expr": "img", "attr": "1-src"])
        }

        // 正则不可编译：简写、对象、管道内、URL 字段、clean
        assertRejected("regex 简写不可编译", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", "regex:(")
        }
        assertRejected("regex 对象不可编译", pointer: "/rules/search/name") { object in
            SourceTestSupport.setRule(&object, "search", "name", ["engine": "regex", "expr": "[", "flags": "i"])
        }
        assertRejected("管道内 regex 不可编译", pointer: "/rules/toc/name/1") { object in
            SourceTestSupport.setRule(&object, "toc", "name", ["css:a", "regex:(?<"])
        }
        assertRejected("URL 字段 regex 不可编译", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "regex:(")
        }
        assertRejected("clean regex 简写不可编译", pointer: "/rules/content/clean/0") { object in
            SourceTestSupport.setRule(&object, "content", "clean", ["regex:("])
        }
        assertRejected("clean regex 对象不可编译", pointer: "/rules/content/clean/0") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "regex", "expr": "[a-", "flags": "i"]])
        }
        assertRejected("clean css 带 flags", pointer: "/rules/content/clean/0/flags") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "css", "expr": "aside", "flags": "i"]])
        }
        assertRejected("clean flags 重复", pointer: "/rules/content/clean/0/flags") { object in
            SourceTestSupport.setRule(&object, "content", "clean", [["engine": "regex", "expr": "a", "flags": "ii"]])
        }
        assertRejected("URL 字段提取器缺表达式", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "css:")
        }
        assertRejected("URL 字段管道为空", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", [Any]())
        }
        assertRejected("URL 字段管道内 regex 不可编译", pointer: "/rules/toc/url/1") { object in
            SourceTestSupport.setRule(&object, "toc", "url", ["css:a", "regex:("])
        }
    }

    // MARK: - 6. L2：请求头黑名单

    func testL2RequestHeaderBlacklistIsCaseInsensitive() throws {
        // 合法头放行
        _ = try validateMutated { $0["headers"] = ["User-Agent": "UA", "X-Requested-With": "XMLHttpRequest"] }

        for name in ["Host", "host", "HOST", "Content-Length", "content-length", "Connection", "Transfer-Encoding", "proxy-connection", "Proxy-Connection"] {
            assertRejected("黑名单请求头 \(name)", pointer: "/headers/\(name)") { object in
                object["headers"] = [name: "x"]
            }
        }
        // 黑名单头混在正常头中同样被拒
        assertRejected("黑名单混在正常头中", pointer: "/headers/Connection") { object in
            object["headers"] = ["Accept": "*/*", "Connection": "keep-alive"]
        }
    }

    // MARK: - 7. L2：URL 模板变量白名单与严格 HTTPS

    func testL2URLTemplateVariablesAndStrictHTTPS() throws {
        // 合法模板
        let valid = try validateMutated { object in
            object["searchUrl"] = "https://books.example.com/search?q={{keyword}}&page=1"
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "https://books.example.com/toc/{{bookUrl}}")
            SourceTestSupport.setRule(&object, "toc", "url", "/toc/{{bookUrl}}")
            SourceTestSupport.setRule(&object, "content", "url", "{{bookUrl}}&chapter={{chapterUrl}}")
            SourceTestSupport.setRule(&object, "search", "detailUrl", "/book/1")
        }
        XCTAssertEqual(valid.rules.content.url, .template("{{bookUrl}}&chapter={{chapterUrl}}"))
        XCTAssertEqual(valid.rules.toc.url, .template("/toc/{{bookUrl}}"))
        XCTAssertEqual(valid.rules.search.detailUrl, .template("/book/1"))

        // 变量不在该字段的白名单内
        assertRejected("searchUrl 用 {{bookUrl}}", pointer: "/searchUrl") { $0["searchUrl"] = "https://books.example.com/s?q={{bookUrl}}" }
        assertRejected("searchUrl 用未知变量", pointer: "/searchUrl") { $0["searchUrl"] = "https://books.example.com/s?q={{kw}}" }
        assertRejected("searchUrl 变量名大小写敏感", pointer: "/searchUrl") { $0["searchUrl"] = "https://books.example.com/s?q={{KEYWORD}}" }
        assertRejected("searchUrl 变量语法不完整", pointer: "/searchUrl") { $0["searchUrl"] = "https://books.example.com/s?q={{keyword" }
        assertRejected("searchUrl 多余右括号", pointer: "/searchUrl") { $0["searchUrl"] = "https://books.example.com/s?q={{keyword}}}" }
        assertRejected("detailUrl 不允许变量", pointer: "/rules/search/detailUrl") { object in
            SourceTestSupport.setRule(&object, "search", "detailUrl", "{{bookUrl}}/detail")
        }
        assertRejected("detail.tocUrl 用 {{chapterUrl}}", pointer: "/rules/detail/tocUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "{{chapterUrl}}")
        }
        assertRejected("detail.coverUrl 不允许变量", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "{{bookUrl}}/cover.jpg")
        }
        assertRejected("detail.coverUrl 模板语法不完整", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "/cover/{{bookUrl.jpg")
        }
        assertRejected("toc.url 用 {{chapterUrl}}", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", "{{chapterUrl}}")
        }
        assertRejected("content.url 用 {{keyword}}", pointer: "/rules/content/url") { object in
            SourceTestSupport.setRule(&object, "content", "url", "{{keyword}}")
        }
        assertRejected("URL 字段含空白", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "/cover/a b.jpg")
        }

        // 默认严格 HTTPS：http:// 的 baseUrl / searchUrl / URL 模板一律拒绝
        assertRejected("http baseUrl", pointer: "/baseUrl") { $0["baseUrl"] = "http://books.example.com" }
        assertRejected("http baseUrl（大写）", pointer: "/baseUrl") { $0["baseUrl"] = "HTTP://books.example.com" }
        assertRejected("http searchUrl", pointer: "/searchUrl") { $0["searchUrl"] = "http://books.example.com/s?q={{keyword}}" }
        assertRejected("http detail.tocUrl 模板", pointer: "/rules/detail/tocUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "http://books.example.com/toc")
        }
        assertRejected("http toc.url 模板", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", "http://books.example.com/toc/{{bookUrl}}")
        }
        assertRejected("非 http(s) 模板协议", pointer: "/rules/detail/coverUrl") { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "ftp://books.example.com/cover.jpg")
        }
        assertRejected("file:// 模板协议被拒", pointer: "/rules/toc/url") { object in
            SourceTestSupport.setRule(&object, "toc", "url", "file:///etc/passwd")
        }

        // 允许 HTTP 的策略（仅自有域名 + ATS 例外 + 构建开关时使用）：同样的 http 书源通过
        let permissive = SourceValidationPolicy(allowInsecureHTTP: true)
        let httpDocument = try validateMutated(policy: permissive) { object in
            object["baseUrl"] = "http://books.example.com"
            object["searchUrl"] = "http://books.example.com/s?q={{keyword}}"
            SourceTestSupport.setRule(&object, "detail", "tocUrl", "http://books.example.com/toc")
            SourceTestSupport.setRule(&object, "toc", "url", "http://books.example.com/toc/{{bookUrl}}")
        }
        XCTAssertEqual(httpDocument.baseUrl, "http://books.example.com")

        // 非 http(s) 协议即使宽松策略也拒绝
        XCTAssertThrowsError(
            try SourceValidator.validate(
                jsonText: SourceTestSupport.jsonString({
                    var object = try SourceTestSupport.exampleDictionary()
                    object["baseUrl"] = "ftp://books.example.com"
                    return object
                }()),
                policy: permissive
            )
        ) { error in
            assertValidationError(error, pointer: "/baseUrl")
        }

        // 非 http(s) 的 URL 模板协议在宽松策略下也拒绝
        XCTAssertThrowsError(
            try validateMutated(policy: permissive) { object in
                SourceTestSupport.setRule(&object, "toc", "url", "file:///toc")
            }
        ) { error in
            assertValidationError(error, pointer: "/rules/toc/url")
        }
    }

    // MARK: - 8. XPath 允许保存并标记

    func testXPathIsAcceptedAndFlagged() throws {
        let document = try validateMutated { object in
            SourceTestSupport.setRule(&object, "search", "list", "xpath://ul[@id='list']/li")
            SourceTestSupport.setRule(&object, "search", "name", "xpath:.//a/text()")
            SourceTestSupport.setRule(&object, "content", "clean", ["xpath://aside", ["engine": "xpath", "expr": "//div[@class='ad']"]])
        }
        XCTAssertTrue(document.usesXPath)
        XCTAssertEqual(document.rules.search.list, .shorthand(engine: .xpath, expr: "//ul[@id='list']/li"))
        XCTAssertEqual(document.rules.content.clean[1], CleanRule(engine: .xpath, expr: "//div[@class='ad']", flags: nil))

        // 只有 xpath 出现在 URL 字段或 only clean 里也要能识别
        let urlOnly = try validateMutated { object in
            SourceTestSupport.setRule(&object, "detail", "coverUrl", "xpath://img/@src")
        }
        XCTAssertTrue(urlOnly.usesXPath)
        let cleanOnly = try validateMutated { object in
            SourceTestSupport.setRule(&object, "content", "clean", ["xpath://aside"])
        }
        XCTAssertTrue(cleanOnly.usesXPath)

        // 空清理列表合法；未使用 xpath 的文档标记为 false
        let noClean = try validateMutated { object in
            SourceTestSupport.setRule(&object, "content", "clean", [Any]())
            SourceTestSupport.setRule(&object, "content", "text", "css:div#content")
        }
        XCTAssertEqual(noClean.rules.content.clean, [])
        XCTAssertFalse(noClean.usesXPath)
    }

    // MARK: - 9. 边界值（与 Schema 的 minimum / maximum / minLength / maxLength 对齐）

    func testBoundaryValuesAtSchemaLimits() throws {
        let document = try validateMutated { object in
            object["name"] = String(repeating: "书", count: 80)
            object["request"] = [
                "timeoutSeconds": 60,
                "retries": 3,
                "minIntervalMs": 10_000,
                "userAgent": String(repeating: "u", count: 512),
            ]
        }
        XCTAssertEqual(document.name.unicodeScalars.count, 80)
        XCTAssertEqual(document.request?.timeoutSeconds, 60)
        XCTAssertEqual(document.request?.retries, 3)
        XCTAssertEqual(document.request?.minIntervalMs, 10_000)

        let lower = try validateMutated { object in
            object["request"] = ["timeoutSeconds": 5, "retries": 0, "minIntervalMs": 0]
        }
        XCTAssertEqual(lower.request?.timeoutSeconds, 5)
        XCTAssertEqual(lower.request?.retries, 0)
        XCTAssertEqual(lower.request?.minIntervalMs, 0)

        // 30 条 clean / 6 段管道 / 20 个头恰好在上限：通过
        let atLimits = try validateMutated { object in
            SourceTestSupport.setRule(&object, "content", "clean", Array(repeating: "css:aside", count: 30))
            SourceTestSupport.setRule(&object, "toc", "name", Array(repeating: "css:a", count: 6))
            var headers: [String: Any] = [:]
            for index in 0..<20 { headers["X-H\(index)"] = "v" }
            object["headers"] = headers
        }
        XCTAssertEqual(atLimits.rules.content.clean.count, 30)
        XCTAssertEqual(atLimits.rules.toc.name.extractors.count, 6)
        XCTAssertEqual(atLimits.headers.count, 20)
    }
}
