import XCTest
import GRDB
@testable import NovelKit

/// 书源规范化验收（M1 批次 3）。
/// 覆盖：规范化输出（键排序、不转义斜杠、request 补齐缺省值、queryCharset 缺省省略）、
/// 键序/空白无关的确定性、`makeBookSource` 字段映射与 `enabled` 覆盖、
/// `prepare` 一站式校验+规范化+经 `BookSourceRepository` 入库联调、非法输入不落库。
final class SourceNormalizerTests: XCTestCase {

    // MARK: - 辅助

    /// 取示例夹具并做可选的顶层改写，返回 JSON 文本。
    private func exampleText(_ mutate: ((inout [String: Any]) -> Void)? = nil) throws -> String {
        var object = try SourceTestSupport.exampleDictionary()
        if let mutate {
            mutate(&object)
        }
        return try SourceTestSupport.jsonString(object)
    }

    /// 取出示例夹具省略 `request` 与 `queryCharset` 后的文本（验证缺省补齐与省略输出）。
    private func minimalRequestText() throws -> String {
        try exampleText { object in
            object.removeValue(forKey: "request")
            object.removeValue(forKey: "queryCharset")
        }
    }

    private func parseObject(_ text: String) throws -> [String: Any] {
        let data = Data(text.utf8)
        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        guard let object = parsed as? [String: Any] else {
            throw NSError(domain: "SourceNormalizerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "不是 JSON 对象"])
        }
        return object
    }

    // MARK: - 1. 示例夹具：规范化输出与文档一致

    func testNormalizeExampleProducesCanonicalJSONColumnsThatMatchTheDocument() throws {
        let text = try SourceTestSupport.exampleJSON()
        let document = try SourceValidator.validate(jsonText: text)
        let normalized = try SourceNormalizer.normalize(document)

        // 示例已显式给出全部 request 字段：文档本身不变
        XCTAssertEqual(normalized.document, document)

        // headers：键排序、不转义斜杠
        XCTAssertEqual(
            normalized.headersJSON,
            #"{"Accept":"application/json, text/html;q=0.9, */*;q=0.5"}"#
        )

        // request：键排序（minIntervalMs < retries < timeoutSeconds < userAgent），保留显式值
        XCTAssertEqual(
            normalized.requestJSON,
            #"{"minIntervalMs":800,"retries":1,"timeoutSeconds":15,"userAgent":"NovelReader/1.0 (personal reader)"}"#
        )

        // rawJSON：键排序、URL 中的 "/" 原样输出、三段 JSON 列是 rawJSON 中对应字段的同一份文本
        XCTAssertEqual(normalized.document.request, SourceRequest(
            timeoutSeconds: 15,
            retries: 1,
            minIntervalMs: 800,
            userAgent: "NovelReader/1.0 (personal reader)"
        ))
        XCTAssertFalse(normalized.rawJSON.contains("\\/"), "rawJSON 不应转义斜杠")
        XCTAssertTrue(normalized.rawJSON.contains(#""baseUrl":"https://books.example.com""#))
        XCTAssertTrue(normalized.rawJSON.contains(#""searchUrl":"https://books.example.com/api/search?q={{keyword}}""#))
        XCTAssertTrue(normalized.rawJSON.contains(#""headers":"# + normalized.headersJSON))
        XCTAssertTrue(normalized.rawJSON.contains(#""request":"# + normalized.requestJSON))
        XCTAssertTrue(normalized.rawJSON.contains(#""rules":"# + normalized.rulesJSON))
        XCTAssertLessThan(
            normalized.rawJSON.range(of: #""baseUrl""#)!.lowerBound,
            normalized.rawJSON.range(of: #""rules""#)!.lowerBound,
            "顶层键按字典序输出：baseUrl 在 rules 之前"
        )

        // 解析 rawJSON 抽查内容
        let raw = try parseObject(normalized.rawJSON)
        XCTAssertEqual(raw["schemaVersion"] as? Int, 1)
        XCTAssertEqual(raw["id"] as? String, "example-public")
        XCTAssertEqual(raw["enabled"] as? Bool, true)
        XCTAssertEqual(raw["charset"] as? String, "utf-8")
        XCTAssertEqual(raw["queryCharset"] as? String, "utf-8")
        XCTAssertEqual(raw["baseUrl"] as? String, "https://books.example.com")
        let rawRules = try XCTUnwrap(raw["rules"] as? [String: Any])
        let parsedRules = try parseObject(normalized.rulesJSON)
        XCTAssertEqual(rawRules as NSDictionary, parsedRules as NSDictionary, "rulesJSON 与 rawJSON.rules 语义相等")
        let content = try XCTUnwrap(parsedRules["content"] as? [String: Any])
        let clean = try XCTUnwrap(content["clean"] as? [Any])
        XCTAssertEqual(clean.count, 2)
        XCTAssertEqual(clean[0] as? String, "css:aside.ad, div.ad, script, style")
        let regexStep = try XCTUnwrap(clean[1] as? [String: Any])
        XCTAssertEqual(regexStep["engine"] as? String, "regex")
        XCTAssertEqual(regexStep["flags"] as? String, "i")
    }

    // MARK: - 2. 键序与空白无关的确定性

    func testNormalizeIsDeterministicAndIgnoresInputKeyOrderAndWhitespace() throws {
        let reordered = #"""
        {
          "rules": {
            "content": {
              "text": "css:#chapter-content",
              "clean": [
                "css:aside.ad, div.ad, script, style",
                {
                  "flags": "i",
                  "expr": "请收藏本站[^\\n]*",
                  "engine": "regex"
                }
              ],
              "url": "{{chapterUrl}}"
            },
            "toc": {
              "url": { "attr": "href", "expr": "a", "engine": "css" },
              "name": "css:a",
              "list": "css:#toc li.chapter"
            },
            "detail": {
              "tocUrl": "{{bookUrl}}",
              "coverUrl": { "expr": "img.book-cover", "attr": "src", "engine": "css" },
              "intro": "css:.book-intro",
              "author": "css:.book-meta .author",
              "name": "css:h1.book-title"
            },
            "search": {
              "latestChapter": "jsonpath:$.latestChapter",
              "detailUrl": "jsonpath:$.url",
              "author": "jsonpath:$.author",
              "name": "jsonpath:$.title",
              "list": "jsonpath:$.data.items[*]"
            }
          },
          "request": { "userAgent": "NovelReader/1.0 (personal reader)", "minIntervalMs": 800, "retries": 1, "timeoutSeconds": 15 },
          "headers": { "Accept": "application/json, text/html;q=0.9, */*;q=0.5" },
          "searchUrl": "https://books.example.com/api/search?q={{keyword}}",
          "baseUrl": "https://books.example.com",
          "queryCharset": "utf-8",
          "charset": "utf-8",
          "enabled": true,
          "name": "示例公开书源（占位，仅演示格式）",
          "id": "example-public",
          "schemaVersion": 1
        }
        """#

        let originalText = try SourceTestSupport.exampleJSON()
        let first = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: originalText))
        let second = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: reordered))
        let again = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: originalText))

        XCTAssertEqual(first, second, "键序与空白不同的同一文档规范化结果应完全一致")
        XCTAssertEqual(first.rawJSON, second.rawJSON)
        XCTAssertEqual(first.headersJSON, second.headersJSON)
        XCTAssertEqual(first.requestJSON, second.requestJSON)
        XCTAssertEqual(first.rulesJSON, second.rulesJSON)
        XCTAssertEqual(first.rawJSON, again.rawJSON, "同一文档多次规范化逐字节一致")

        // 再套一层：规范化产物重新校验、重新规范化后不变（幂等）
        let third = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: first.rawJSON))
        XCTAssertEqual(third.rawJSON, first.rawJSON, "规范化是幂等的")
        XCTAssertEqual(third.requestJSON, first.requestJSON)
        XCTAssertEqual(third.headersJSON, first.headersJSON)
        XCTAssertEqual(third.rulesJSON, first.rulesJSON)
    }

    // MARK: - 3. request 缺省补齐 / queryCharset 缺省省略

    func testNormalizeFillsRequestDefaultsWhenRequestIsOmitted() throws {
        XCTAssertEqual(SourceRequestDefaults.timeoutSeconds, 15)
        XCTAssertEqual(SourceRequestDefaults.retries, 1)
        XCTAssertEqual(SourceRequestDefaults.minIntervalMs, 1000)
        XCTAssertTrue(SourceRequestDefaults.timeoutSecondsRange.contains(15))
        XCTAssertTrue(SourceRequestDefaults.retriesRange.contains(1))
        XCTAssertTrue(SourceRequestDefaults.minIntervalMsRange.contains(1000))

        let text = try minimalRequestText()
        let document = try SourceValidator.validate(jsonText: text)
        XCTAssertNil(document.request, "校验阶段不补缺省：原文省略 request 时为 nil")
        XCTAssertNil(document.queryCharset)

        let normalized = try SourceNormalizer.normalize(document)
        XCTAssertEqual(normalized.document.request, SourceRequest())
        XCTAssertEqual(
            normalized.document.request,
            SourceRequest(timeoutSeconds: 15, retries: 1, minIntervalMs: 1000, userAgent: nil)
        )
        XCTAssertEqual(
            normalized.requestJSON,
            #"{"minIntervalMs":1000,"retries":1,"timeoutSeconds":15}"#
        )
        XCTAssertTrue(normalized.rawJSON.contains(#""request":"# + normalized.requestJSON))
        XCTAssertFalse(normalized.rawJSON.contains("userAgent"), "userAgent 缺省时不输出")
        XCTAssertFalse(normalized.rawJSON.contains("queryCharset"), "queryCharset 缺省时省略")
        XCTAssertTrue(normalized.rawJSON.contains(#""enabled":true"#))
        XCTAssertTrue(normalized.rawJSON.contains(#""headers":"# + normalized.headersJSON))

        let raw = try parseObject(normalized.rawJSON)
        XCTAssertNil(raw["queryCharset"])
        let rawRequest = try XCTUnwrap(raw["request"] as? [String: Any])
        XCTAssertEqual(rawRequest["timeoutSeconds"] as? Int, 15)
        XCTAssertEqual(rawRequest["retries"] as? Int, 1)
        XCTAssertEqual(rawRequest["minIntervalMs"] as? Int, 1000)
        XCTAssertNil(rawRequest["userAgent"])
        XCTAssertEqual((rawRequest as NSDictionary).count, 3)
    }

    func testNormalizeFillsMissingRequestFieldsIndividually() throws {
        // 仅给出 timeoutSeconds
        let onlyTimeout = try exampleText { object in
            object["request"] = ["timeoutSeconds": 30]
        }
        let first = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: onlyTimeout))
        XCTAssertEqual(first.document.request, SourceRequest(timeoutSeconds: 30, retries: 1, minIntervalMs: 1000, userAgent: nil))
        XCTAssertEqual(
            first.requestJSON,
            #"{"minIntervalMs":1000,"retries":1,"timeoutSeconds":30}"#
        )

        // 给出 retries / minIntervalMs / userAgent，省略 timeoutSeconds；0 是显式值不是缺省
        let partial = try exampleText { object in
            object["request"] = ["retries": 0, "minIntervalMs": 0, "userAgent": "UA"]
        }
        let second = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: partial))
        XCTAssertEqual(second.document.request, SourceRequest(timeoutSeconds: 15, retries: 0, minIntervalMs: 0, userAgent: "UA"))
        XCTAssertEqual(
            second.requestJSON,
            #"{"minIntervalMs":0,"retries":0,"timeoutSeconds":15,"userAgent":"UA"}"#
        )

        // 空对象 request{}
        let empty = try exampleText { object in
            object["request"] = [String: Any]()
        }
        let third = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: empty))
        XCTAssertEqual(third.document.request, SourceRequest())
        XCTAssertEqual(third.requestJSON, #"{"minIntervalMs":1000,"retries":1,"timeoutSeconds":15}"#)
    }

    // MARK: - 4. makeBookSource 字段映射与 enabled 覆盖

    func testMakeBookSourceMapsEveryFieldAndAppliesOverrides() throws {
        let normalized = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: try minimalRequestText()))

        let record = normalized.makeBookSource(now: 1234.5)
        XCTAssertEqual(record.id, "example-public")
        XCTAssertEqual(record.name, "示例公开书源（占位，仅演示格式）")
        XCTAssertTrue(record.enabled, "enabled 取文档值")
        XCTAssertEqual(record.schemaVersion, 1)
        XCTAssertEqual(record.charset, .utf8)
        XCTAssertNil(record.queryCharset)
        XCTAssertEqual(record.baseURL, "https://books.example.com")
        XCTAssertEqual(record.searchURL, "https://books.example.com/api/search?q={{keyword}}")
        XCTAssertEqual(record.headersJSON, normalized.headersJSON)
        XCTAssertEqual(record.requestJSON, normalized.requestJSON)
        XCTAssertEqual(record.rulesJSON, normalized.rulesJSON)
        XCTAssertEqual(record.rawJSON, normalized.rawJSON)
        XCTAssertEqual(record.createdAt, 1234.5)
        XCTAssertEqual(record.updatedAt, 1234.5)
        XCTAssertNil(record.lastTestedAt, "新组装的记录不带上次测试结果")
        XCTAssertNil(record.lastTestOK)
        XCTAssertNil(record.lastError)

        // 运行时开关覆盖：enabled=false 只改记录列，raw_json 仍保持文档本身
        let disabled = normalized.makeBookSource(now: 2000, enabled: false)
        XCTAssertFalse(disabled.enabled)
        XCTAssertEqual(disabled.updatedAt, 2000)
        XCTAssertEqual(disabled.createdAt, 2000)
        XCTAssertEqual(disabled.rawJSON, normalized.rawJSON, "enabled 覆盖不改 raw_json")
        XCTAssertTrue(disabled.rawJSON.contains(#""enabled":true"#))

        // 文档 enabled=false 时被 enabled=true 覆盖（如用户重新启用后编辑保存）
        let docDisabledText = try exampleText { object in object["enabled"] = false }
        let docDisabled = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: docDisabledText))
        let reenabled = docDisabled.makeBookSource(now: 3000, enabled: true)
        XCTAssertTrue(reenabled.enabled)
        XCTAssertTrue(reenabled.rawJSON.contains(#""enabled":false"#))
        XCTAssertFalse(docDisabled.makeBookSource(now: 3000).enabled, "不传 enabled 时取文档值")
    }

    // MARK: - 5. prepare 一站式：校验 + 规范化 + 经仓储入库

    func testPrepareValidatesNormalizesAndPersistsThroughRepository() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        let text = try minimalRequestText()

        let prepared = try SourceNormalizer.prepare(jsonText: text, now: 100)
        XCTAssertEqual(prepared.requestJSON, #"{"minIntervalMs":1000,"retries":1,"timeoutSeconds":15}"#)
        XCTAssertNil(prepared.queryCharset)
        XCTAssertEqual(prepared.createdAt, 100)
        XCTAssertEqual(prepared.updatedAt, 100)
        XCTAssertTrue(prepared.enabled)

        // 经 2a 的列一致性核对入库：request 缺省值必须与 BookSourceColumnCheck 的缺省规则一致
        let stored = try repository.upsert(prepared)
        XCTAssertEqual(stored, prepared)
        XCTAssertEqual(try repository.fetchAll(), [stored])

        try database.reader.read { db in
            let requestText = try String.fetchOne(
                db,
                sql: "SELECT request_json FROM book_source WHERE id = ?",
                arguments: ["example-public"]
            )
            XCTAssertEqual(requestText, prepared.requestJSON)
            let rawText = try String.fetchOne(
                db,
                sql: "SELECT raw_json FROM book_source WHERE id = ?",
                arguments: ["example-public"]
            )
            XCTAssertEqual(rawText, prepared.rawJSON)
            let queryCharset = try String.fetchOne(
                db,
                sql: "SELECT query_charset FROM book_source WHERE id = ?",
                arguments: ["example-public"]
            )
            XCTAssertNil(queryCharset, "queryCharset 缺省时 DB 列为 NULL")
            let enabled = try Int.fetchOne(
                db,
                sql: "SELECT enabled FROM book_source WHERE id = ?",
                arguments: ["example-public"]
            )
            XCTAssertEqual(enabled, 1)
        }

        // 启停只改开关列，不重写 raw_json
        try repository.setEnabled(id: "example-public", enabled: false, now: 150)
        let toggled = try XCTUnwrap(try repository.fetch(id: "example-public"))
        XCTAssertFalse(toggled.enabled)
        XCTAssertEqual(toggled.updatedAt, 150)
        XCTAssertEqual(toggled.rawJSON, prepared.rawJSON)

        // 编辑保存：传 enabled=当前开关（保留禁用状态），raw_json 仍为文档本身
        let edited = try SourceNormalizer.prepare(jsonText: text, now: 200, enabled: false)
        let editedStored = try repository.upsert(edited)
        XCTAssertEqual(editedStored.createdAt, 100, "更新保留库中 created_at")
        XCTAssertEqual(editedStored.updatedAt, 200)
        XCTAssertFalse(editedStored.enabled)
        XCTAssertEqual(editedStored.rawJSON, prepared.rawJSON)
        XCTAssertEqual(try repository.count(), 1)

        // prepare 直接传 enabled=false（如导入时强制禁用）
        let forced = try SourceNormalizer.prepare(data: Data(text.utf8), now: 300, enabled: false)
        XCTAssertFalse(forced.enabled)
        XCTAssertTrue(forced.rawJSON.contains(#""enabled":true"#))

        // 同一份缺省文本再次 prepare：结果逐字节一致（默认值与 SourceRequestDefaults 对齐）
        let defaultPrepared = try SourceNormalizer.prepare(jsonText: text, now: 400)
        XCTAssertEqual(defaultPrepared.requestJSON, prepared.requestJSON)
        XCTAssertEqual(defaultPrepared.rawJSON, prepared.rawJSON)
        XCTAssertEqual(defaultPrepared.enabled, prepared.enabled)
    }

    // MARK: - 6. 非法输入：抛校验错误、带指针、不落库

    func testPrepareRejectsInvalidSourcesWithoutTouchingTheDatabase() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        // request.retries 越界
        let badRetries = try exampleText { object in
            object["request"] = ["timeoutSeconds": 15, "retries": 9, "minIntervalMs": 100]
        }
        XCTAssertThrowsError(try SourceNormalizer.prepare(jsonText: badRetries, now: 1)) { error in
            assertValidationError(error, pointer: "/request/retries")
        }

        // 严格 HTTPS 下 http:// 被拒，指针指向 searchUrl
        let insecure = try exampleText { object in
            object["searchUrl"] = "http://books.example.com/api/search?q={{keyword}}"
        }
        XCTAssertThrowsError(try SourceNormalizer.prepare(jsonText: insecure, now: 1)) { error in
            assertValidationError(error, pointer: "/searchUrl")
        }
        XCTAssertEqual(try repository.count(), 0, "校验失败不落库")

        // 未知字段同样不落库
        let unknown = try exampleText { object in object["extra"] = true }
        XCTAssertThrowsError(try SourceNormalizer.prepare(jsonText: unknown, now: 1)) { error in
            assertValidationError(error, pointer: "/extra")
        }

        // 非法 JSON
        XCTAssertThrowsError(try SourceNormalizer.prepare(jsonText: "{", now: 1)) { error in
            assertValidationError(error, pointer: "")
        }

        // 显式允许 http 时通过校验并可入库
        let allowed = try SourceNormalizer.prepare(
            jsonText: insecure,
            now: 10,
            policy: SourceValidationPolicy(allowInsecureHTTP: true)
        )
        XCTAssertEqual(allowed.searchURL, "http://books.example.com/api/search?q={{keyword}}")
        let stored = try repository.upsert(allowed)
        XCTAssertEqual(stored.id, "example-public")
        XCTAssertEqual(stored.searchURL, "http://books.example.com/api/search?q={{keyword}}")
        XCTAssertEqual(try repository.count(), 1)
    }
}
