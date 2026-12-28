import XCTest
@testable import NovelKit

/// 提取器验收（设计方案 3.3 / M2 验收：CSS 文本与属性、正则 group/flags、JSONPath 子集、管道与空结果、XPath 关闭）。
final class ExtractorTests: XCTestCase {

    // MARK: - 构造辅助

    private func css(_ expr: String, attr: String? = nil) -> Extractor {
        if let attr {
            return .object(ExtractorObject(engine: .css, expr: expr, attr: attr, group: nil, flags: nil))
        }
        return .shorthand(engine: .css, expr: expr)
    }

    private func regex(_ expr: String, group: Int? = nil, flags: String? = nil) -> Extractor {
        if group == nil && flags == nil {
            return .shorthand(engine: .regex, expr: expr)
        }
        return .object(ExtractorObject(engine: .regex, expr: expr, attr: nil, group: group, flags: flags))
    }

    private func jsonpath(_ expr: String) -> Extractor {
        .shorthand(engine: .jsonpath, expr: expr)
    }

    private func xpath(_ expr: String) -> Extractor {
        .shorthand(engine: .xpath, expr: expr)
    }

    private func field(_ extractor: Extractor) -> Field {
        .single(extractor)
    }

    private func apiValue() throws -> JSONValue {
        try JSONPath.parseJSONValue(from: try Fixture.data("api.json"))
    }

    // MARK: - CSS：字段上下文

    func testCSSFieldExtractionOnDetailFixture() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))

        XCTAssertEqual(try Extractors.fieldString(field(css("h1.book-title")), in: document), "星海拾遗")
        XCTAssertEqual(try Extractors.fieldString(field(css(".book-meta .author")), in: document), "林间客")

        // 块感知文本：<br> 与块级边界转为换行，空白规范化后首尾清理
        XCTAssertEqual(
            try Extractors.fieldString(field(css(".book-intro")), in: document),
            "第一段：少年在星海边捡到一枚会发光的碎片。\n第二段：碎片指引他踏上寻找失落灯塔的旅途。"
        )
    }

    func testCSSAttrReturnsAttributeValueOrEmptyString() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        XCTAssertEqual(
            try Extractors.fieldString(field(css("img.book-cover", attr: "src")), in: document),
            "../covers/1001.jpg"
        )
        // 属性不存在：空串（不是错误）
        XCTAssertEqual(try Extractors.fieldString(field(css("img.book-cover", attr: "data-missing")), in: document), "")
        // 元素没有匹配：空串
        XCTAssertEqual(try Extractors.fieldString(field(css("img.no-such-cover", attr: "src")), in: document), "")
    }

    func testCSSEmptyMatchIsEmptyNotError() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        XCTAssertEqual(try Extractors.fieldString(field(css(".no-such-class")), in: document), "")
        XCTAssertEqual(try Extractors.listItems(css(".no-such-class"), from: document).count, 0)
    }

    // MARK: - CSS：列表上下文与字符串作用域

    func testCSSListReturnsAllMatchedElementsInDocumentOrder() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        let items = try Extractors.listItems(css("#toc li.chapter"), from: document)
        XCTAssertEqual(items.count, 4)

        let names = try items.map { try Extractors.fieldString(field(css("a")), in: $0) }
        XCTAssertEqual(names, ["第一章 星海之畔", "第二章 发光的碎片", "第三章 灯塔的方向", ""])

        let hrefs = try items.map { try Extractors.fieldString(field(css("a", attr: "href")), in: $0) }
        XCTAssertEqual(hrefs, ["/book/1001/1.html", "/book/1001/2.html", "1001/3.html", ""])
    }

    func testCSSOnStringScopeParsesHTMLFragment() throws {
        let fragment = ExtractionInput.string("<div class='x'><b>粗体</b> 普通文本</div>")
        XCTAssertEqual(try Extractors.fieldString(field(css("div.x")), in: fragment), "粗体 普通文本")
        XCTAssertEqual(try Extractors.fieldString(field(css("b")), in: fragment), "粗体")
        XCTAssertEqual(try Extractors.listItems(css("b"), from: fragment).count, 1)
    }

    func testCSSOnJSONScopeIsTypeError() throws {
        let json = ExtractionInput.json(try apiValue())
        assertAppError(try Extractors.fieldString(field(css("h1")), in: json)) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("jsonpath"), message)
        }
        assertAppError(try Extractors.listItems(css("h1"), from: json)) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }
    }

    // MARK: - 正则

    func testRegexFieldGroupAndWholeMatch() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        // group 缺省（0）= 整个匹配
        XCTAssertEqual(
            try Extractors.fieldString(field(regex(#"<h1 class="book-title">([^<]+)</h1>"#)), in: document),
            #"<h1 class="book-title">星海拾遗</h1>"#
        )
        // group 1 = 第一个捕获组
        XCTAssertEqual(
            try Extractors.fieldString(field(regex(#"<h1 class="book-title">([^<]+)</h1>"#, group: 1)), in: document),
            "星海拾遗"
        )
        // 没有匹配 → 空串
        XCTAssertEqual(try Extractors.fieldString(field(regex("不存在的模式")), in: document), "")
    }

    func testRegexGroupOutOfRangeIsParsingError() throws {
        let input = ExtractionInput.string("abc")
        assertAppError(try Extractors.fieldString(field(regex("(a)(b)", group: 5)), in: input)) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("group=5"), message)
        }
        assertAppError(try Extractors.listItems(regex("(a)(b)", group: 5), from: input)) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }
    }

    func testRegexFlags() throws {
        let text = ExtractionInput.string("Hello World")

        // i：忽略大小写
        XCTAssertEqual(try Extractors.fieldString(field(regex("hello", flags: "i")), in: text), "Hello")
        XCTAssertEqual(try Extractors.fieldString(field(regex("hello")), in: text), "")

        // m：^ / $ 按行匹配
        let multiLine = ExtractionInput.string("alpha\nbeta\ngamma")
        XCTAssertEqual(try Extractors.fieldString(field(regex("^b.*$", flags: "m")), in: multiLine), "beta")
        XCTAssertEqual(try Extractors.fieldString(field(regex("^b.*$")), in: multiLine), "")

        // s：. 匹配换行
        let withNewline = ExtractionInput.string("a\nc")
        XCTAssertEqual(try Extractors.fieldString(field(regex("a.c", flags: "s")), in: withNewline), "a\nc")
        XCTAssertEqual(try Extractors.fieldString(field(regex("a.c")), in: withNewline), "")

        // x：忽略模式里的空白与注释
        let plain = ExtractionInput.string("abc")
        XCTAssertEqual(try Extractors.fieldString(field(regex("a b # 注释\n c", flags: "x")), in: plain), "abc")

        // 组合标志
        XCTAssertEqual(try Extractors.fieldString(field(regex("HELLO\\s+WORLD", flags: "i")), in: text), "Hello World")
    }

    func testRegexListReturnsAllMatchesWithSelectedGroup() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        let pattern = #"<li class="chapter"><a href="([^"]+)">([^<]*)</a></li>"#

        let names = try Extractors.listItems(regex(pattern, group: 2), from: document)
        XCTAssertEqual(names.count, 3)
        let nameTexts = try names.map { try Extractors.finalize($0) }
        XCTAssertEqual(nameTexts, ["第一章 星海之畔", "第二章 发光的碎片", "第三章 灯塔的方向"])

        let hrefs = try Extractors.listItems(regex(pattern, group: 1), from: document)
        let hrefTexts = try hrefs.map { try Extractors.finalize($0) }
        XCTAssertEqual(hrefTexts, ["/book/1001/1.html", "/book/1001/2.html", "1001/3.html"])

        // 缺省 group 0：整个匹配
        let whole = try Extractors.listItems(regex(pattern), from: document)
        XCTAssertEqual(whole.count, 3)
        XCTAssertEqual(try Extractors.finalize(whole[0]), #"<li class="chapter"><a href="/book/1001/1.html">第一章 星海之畔</a></li>"#)

        // 无匹配 → 空数组
        XCTAssertTrue(try Extractors.listItems(regex("zzz-no-match"), from: document).isEmpty)
    }

    func testRegexOnJSONScopeUsesCompactJSONText() throws {
        let input = ExtractionInput.json(try apiValue())
        XCTAssertEqual(try Extractors.fieldString(field(regex(#""total":(\d+)"#, group: 1)), in: input), "3")
        XCTAssertEqual(try Extractors.fieldString(field(regex("沈青")), in: input), "沈青")
    }

    // MARK: - JSONPath

    func testJSONPathListAndFieldOnAPIFixture() throws {
        let input = ExtractionInput.json(try apiValue())

        // [*] 通配：多结果 item
        let items = try Extractors.listItems(jsonpath("$.data.items[*]"), from: input)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.title")), in: items[0]), "星海拾遗")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.author")), in: items[1]), "沈青")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.url")), in: items[2]), "")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.latestChapter")), in: items[0]), "第十二章 归途")

        // 结果为数组（无通配）：返回数组元素
        let arrayItems = try Extractors.listItems(jsonpath("$.data.items"), from: input)
        XCTAssertEqual(arrayItems.count, 3)
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.title")), in: arrayItems[2]), "无链接条目")

        // .key / [n] / ['key']
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.data.items[1].title")), in: input), "雾中灯塔")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$['data']['items'][0]['author']")), in: input), "林间客")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.data.items[0].id")), in: input), "1001")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.data.items[1].finished")), in: input), "true")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.code")), in: input), "0")

        // ..key 递归
        let authors = try Extractors.listItems(jsonpath("$..author"), from: input)
        XCTAssertEqual(try authors.map { try Extractors.finalize($0) }, ["林间客", "沈青", "某人"])

        // [*].key 组合
        let titles = try Extractors.listItems(jsonpath("$.data.items[*].title"), from: input)
        XCTAssertEqual(try titles.map { try Extractors.finalize($0) }, ["星海拾遗", "雾中灯塔", "无链接条目"])
    }

    func testJSONPathScalarTypesAndNonScalarFieldError() throws {
        let raw = #"{"count": 3, "price": 1.5, "ratio": 2.0, "flag": true, "none": null, "tags": ["a", "b"], "empty": []}"#
        let input = ExtractionInput.json(try JSONPath.parseJSONValue(from: Data(raw.utf8)))

        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.count")), in: input), "3")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.price")), in: input), "1.5")
        // 整数值的浮点数去掉多余的 .0
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.ratio")), in: input), "2")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.flag")), in: input), "true")

        // null / 缺失 → 空
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.none")), in: input), "")
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.missing")), in: input), "")

        // 对象/数组作为字段值 → 类型错误
        assertAppError(try Extractors.fieldString(field(jsonpath("$.tags")), in: input)) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("标量"), message)
        }
        assertAppError(try Extractors.fieldString(field(jsonpath("$")), in: input)) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }

        // 空数组列表 → 空
        XCTAssertTrue(try Extractors.listItems(jsonpath("$.empty[*]"), from: input).isEmpty)
        XCTAssertTrue(try Extractors.listItems(jsonpath("$.missing[*]"), from: input).isEmpty)
    }

    func testJSONPathRejectsUnsupportedSyntaxWithValidationError() {
        for expr in ["$.items[0:2]", "$.items[?(@.a)]", "$.items[(@.length-1)]", "$..[0]", "data.items", "$.items[", "$.items.*"] {
            assertAppError(try JSONPath.parse(expr)) { error in
                guard case .validation = error else { return XCTFail("\(expr) 应为 validation，实际 \(error)") }
            }
        }
    }

    func testJSONPathOnHTMLScopeIsTypeError() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        assertAppError(try Extractors.fieldString(field(jsonpath("$.data")), in: document)) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("JSON"), message)
        }
        assertAppError(try Extractors.listItems(jsonpath("$.data[*]"), from: document)) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }
    }

    func testJSONPathOnStringScopeParsesJSONFragment() throws {
        let fragment = ExtractionInput.string(#"{"title": "片段书名", "tags": ["x", "y"]}"#)
        XCTAssertEqual(try Extractors.fieldString(field(jsonpath("$.title")), in: fragment), "片段书名")
        // 非 JSON 文本 → parsing
        assertAppError(try Extractors.fieldString(field(jsonpath("$.title")), in: .string("不是 JSON"))) { error in
            guard case .parsing = error else { return XCTFail("应为 parsing，实际 \(error)") }
        }
    }

    // MARK: - 管道与空结果

    func testFieldPipelineExecutesInOrder() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        let pipe = Field.pipe([
            css("div.book-intro"),
            regex("第一段：([^<\\n]+)", group: 1)
        ])
        XCTAssertEqual(try Extractors.fieldString(pipe, in: document), "少年在星海边捡到一枚会发光的碎片。")

        // 字符串 → 正则 → CSS 片段：前一个输出作为后一个输入
        let chain: [Extractor] = [
            regex(#"<body[\s\S]*"#),
            regex(#"<span class="author">([^<]+)</span>"#, group: 1)
        ]
        XCTAssertEqual(try Extractors.fieldString(.pipe(chain), in: document), "林间客")
    }

    func testEmptyResultTerminatesPipeline() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        XCTAssertEqual(try Extractors.fieldString(.pipe([css(".missing"), regex("(.+)"), css("a")]), in: document), "")
        XCTAssertEqual(try Extractors.fieldString(.pipe([regex("zzz-no-match"), css("a")]), in: document), "")
        // 前一步空结果直接终止管道：后续的 jsonpath 不会在 HTML 作用域上被求值（否则会报作用域类型错误）
        XCTAssertEqual(try Extractors.fieldString(.pipe([css(".missing"), jsonpath("$.x")]), in: document), "")
        XCTAssertEqual(try Extractors.fieldString(.pipe([regex("zzz-no-match"), jsonpath("$.x")]), in: document), "")

        // 对照：jsonpath 直接作用于 HTML 文档是作用域类型错误（parsing），而不是“空结果”
        assertAppError(try Extractors.fieldString(.pipe([jsonpath("$.x"), css("a")]), in: document)) { error in
            guard case let .parsing(message) = error else { return XCTFail("应为 parsing，实际 \(error)") }
            XCTAssertTrue(message.contains("JSONPath"), message)
        }
    }

    func testRegexListItemsFeedCSSFieldPipeline() throws {
        let document = ExtractionInput.document(try Fixture.html("detail.html"))
        let items = try Extractors.listItems(regex(#"<li class="chapter">.*?</li>"#), from: document)
        // 夹具中第 4 个 `<li class="chapter">` 为空节点：正则列表与 CSS 列表一样返回所有匹配项（含空项），不做隐式过滤
        XCTAssertEqual(items.count, 4)
        let names = try items.map { try Extractors.fieldString(field(css("a")), in: $0) }
        XCTAssertEqual(names, ["第一章 星海之畔", "第二章 发光的碎片", "第三章 灯塔的方向", ""])
        // 正则列表项上的正则字段
        let hrefs = try items.map { try Extractors.fieldString(field(regex(#"href="([^"]+)""#, group: 1)), in: $0) }
        XCTAssertEqual(hrefs, ["/book/1001/1.html", "/book/1001/2.html", "1001/3.html", ""])
    }

    // MARK: - XPath（默认关闭）

    func testXPathExtractorIsUnsupportedWhenEngineDisabled() throws {
        XCTAssertFalse(XPathEngine.isEnabled)
        let document = ExtractionInput.document(try Fixture.html("detail.html"))

        assertAppError(try Extractors.listItems(xpath("//li[@class='chapter']"), from: document)) { error in
            XCTAssertEqual(error, .unsupportedEngine("xpath"))
        }
        assertAppError(try Extractors.fieldString(field(xpath("//h1")), in: document)) { error in
            XCTAssertEqual(error, .unsupportedEngine("xpath"))
        }
        // 管道中间出现 xpath 也要报不支持，而不是跳过
        assertAppError(try Extractors.fieldString(.pipe([css("h1.book-title"), xpath("//h1")]), in: document)) { error in
            XCTAssertEqual(error, .unsupportedEngine("xpath"))
        }
    }
}
