import XCTest
import GRDB
@testable import NovelKit

/// 书源仓储验收（M1 批次 2a）。
/// 覆盖：4 个 JSON 列 + 派生列单事务写入、更新保留 created_at、request 缺省补齐、
/// 列不一致拒绝且不留脏数据、批量 upsert 原子性、启停、测试结果记录、排序/过滤/删除。
final class BookSourceRepositoryTests: XCTestCase {

    private func makeRepository(_ database: AppDatabase) -> BookSourceRepository {
        BookSourceRepository(writer: database.writer)
    }

    // MARK: - 1. 4 个 JSON 列 + 派生列单事务写入

    func testUpsertWritesFourJSONColumnsAndDerivedColumns() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        let source = makeBookSource(id: "s1")

        let stored = try repository.upsert(source)
        XCTAssertEqual(stored, source, "落库记录应与入参完全一致（含 4 个 JSON 列与全部派生列）")
        XCTAssertEqual(try repository.count(), 1)
        XCTAssertEqual(try repository.fetch(id: "s1"), source)
        XCTAssertNil(try repository.fetch(id: "nope"))

        try database.reader.read { db in
            func text(_ column: String) throws -> String? {
                try String.fetchOne(db, sql: "SELECT \(column) FROM book_source WHERE id = ?", arguments: ["s1"])
            }
            XCTAssertEqual(try text("headers_json"), source.headersJSON)
            XCTAssertEqual(try text("request_json"), source.requestJSON)
            XCTAssertEqual(try text("rules_json"), source.rulesJSON)
            XCTAssertEqual(try text("raw_json"), source.rawJSON)
            XCTAssertEqual(try text("name"), "测试书源")
            XCTAssertEqual(try text("charset"), "utf-8")
            XCTAssertEqual(try text("query_charset"), "utf-8")
            XCTAssertEqual(try text("base_url"), "https://books.example.com")
            XCTAssertEqual(try text("search_url"), "https://books.example.com/api/search?q={{keyword}}")
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT schema_version FROM book_source WHERE id = ?", arguments: ["s1"]),
                1
            )
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT enabled FROM book_source WHERE id = ?", arguments: ["s1"]),
                1
            )
        }
    }

    // MARK: - 2. 更新：保留 created_at，其余列以入参为准

    func testUpsertPreservesCreatedAtAndOverwritesOtherColumnsOnUpdate() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        let original = makeBookSource(id: "s1", createdAt: 1000, updatedAt: 1000)
        try repository.upsert(original)

        // request_json 的键顺序与 raw 不同，但语义相等；raw 的 request 含 userAgent
        let edited = makeBookSource(
            id: "s1",
            name: "改名后的书源",
            enabled: false,
            charset: .gb18030,
            queryCharset: nil,
            baseURL: "https://books2.example.com",
            searchURL: "https://books2.example.com/s?q={{keyword}}",
            headersJSON: #"{"Accept":"text/html","X-Note":"v2"}"#,
            rawRequestJSON: #"{"timeoutSeconds":20,"retries":2,"minIntervalMs":500,"userAgent":"NovelReader/2"}"#,
            requestJSON: #"{"minIntervalMs":500,"retries":2,"timeoutSeconds":20,"userAgent":"NovelReader/2"}"#,
            rulesJSON: #"{"search":{"list":"css:.item"},"detail":{},"toc":{},"content":{}}"#,
            createdAt: 9999,
            updatedAt: 2000,
            lastTestedAt: 1500,
            lastTestOK: true
        )
        let stored = try repository.upsert(edited)

        var expected = edited
        expected.createdAt = 1000
        XCTAssertEqual(stored, expected, "更新保留原 created_at，其余列以入参为准")
        XCTAssertEqual(stored.createdAt, 1000)
        XCTAssertEqual(stored.updatedAt, 2000)
        XCTAssertEqual(stored.lastTestedAt, 1500)
        XCTAssertEqual(stored.lastTestOK, true)
        XCTAssertEqual(try repository.fetch(id: "s1"), expected)
        XCTAssertEqual(try repository.count(), 1, "按 id upsert 不应产生第二行")

        try database.reader.read { db in
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT charset FROM book_source WHERE id = ?", arguments: ["s1"]),
                "gb18030"
            )
            XCTAssertNil(try String.fetchOne(db, sql: "SELECT query_charset FROM book_source WHERE id = ?", arguments: ["s1"]))
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT headers_json FROM book_source WHERE id = ?", arguments: ["s1"]),
                edited.headersJSON
            )
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT request_json FROM book_source WHERE id = ?", arguments: ["s1"]),
                edited.requestJSON
            )
            XCTAssertEqual(
                try String.fetchOne(db, sql: "SELECT raw_json FROM book_source WHERE id = ?", arguments: ["s1"]),
                edited.rawJSON
            )
            XCTAssertEqual(
                try Int.fetchOne(db, sql: "SELECT enabled FROM book_source WHERE id = ?", arguments: ["s1"]),
                0
            )
        }
    }

    // MARK: - 3. request 缺省值补齐后再比较

    func testUpsertNormalizesOmittedOrPartialRequestBeforeComparing() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)

        // raw 未给出 request：request_json 应为三条缺省值
        let omitted = makeBookSource(
            id: "s-no-request",
            rawRequestJSON: nil,
            requestJSON: #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":1000}"#
        )
        try repository.upsert(omitted)

        // raw 只给出部分 request：其余按缺省值补齐后与 request_json 比较（键顺序与空白不敏感）
        let partial = makeBookSource(
            id: "s-partial",
            rawRequestJSON: #"{"minIntervalMs":800}"#,
            requestJSON: #"{ "minIntervalMs" : 800, "retries" : 1, "timeoutSeconds" : 15 }"#
        )
        try repository.upsert(partial)
        XCTAssertEqual(try repository.count(), 2)

        // request_json 少写缺省字段 → 与补齐后的 raw 不一致
        let missingDefaults = makeBookSource(
            id: "s-bad-request",
            rawRequestJSON: #"{"minIntervalMs":800}"#,
            requestJSON: #"{"minIntervalMs":800}"#
        )
        XCTAssertThrowsError(try repository.upsert(missingDefaults)) { error in
            assertValidationError(error, pointer: "/request")
        }

        // request_json 多出 raw 中没有的 userAgent → 不一致
        let addedUserAgent = makeBookSource(
            id: "s-bad-request-2",
            rawRequestJSON: #"{"minIntervalMs":800}"#,
            requestJSON: #"{"timeoutSeconds":15,"retries":1,"minIntervalMs":800,"userAgent":"X"}"#
        )
        XCTAssertThrowsError(try repository.upsert(addedUserAgent)) { error in
            assertValidationError(error, pointer: "/request")
        }

        XCTAssertEqual(try repository.count(), 2, "被拒绝的书源不得写入")
        XCTAssertNil(try repository.fetch(id: "s-bad-request"))
        XCTAssertNil(try repository.fetch(id: "s-bad-request-2"))
    }

    // MARK: - 4. 列与 raw_json 不一致：拒绝且不留脏数据，也不破坏已有行

    func testUpsertRejectsInconsistentColumnsAndLeavesDatabaseUntouched() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        let valid = makeBookSource(id: "s1")

        let cases: [(name: String, pointer: String, mutate: (inout BookSource) -> Void)] = [
            ("id 不一致", "/id", { $0.id = "s2" }),
            ("name 不一致", "/name", { $0.name = "另一个名字" }),
            ("base_url 不一致", "/baseUrl", { $0.baseURL = "https://other.example.com" }),
            ("search_url 不一致", "/searchUrl", { $0.searchURL = "https://books.example.com/api/search?q=other" }),
            ("charset 不一致", "/charset", { $0.charset = .gbk }),
            ("query_charset 不一致", "/queryCharset", { $0.queryCharset = .gbk }),
            ("query_charset 多出", "/queryCharset", { $0.queryCharset = nil }),
            ("headers_json 内容不一致", "/headers", { $0.headersJSON = #"{"Accept":"text/html"}"# }),
            ("headers_json 不是 JSON", "/headers", { $0.headersJSON = "not json" }),
            ("headers_json 不是对象", "/headers", { $0.headersJSON = "[]" }),
            ("rules_json 多出字段", "/rules", { $0.rulesJSON = #"{"search":{},"detail":{},"toc":{},"content":{},"extra":{}}"# }),
            ("rules_json 不是 JSON", "/rules", { $0.rulesJSON = "{broken" }),
            ("request_json 数值不一致", "/request", { $0.requestJSON = #"{"timeoutSeconds":15,"retries":2,"minIntervalMs":1000}"# }),
            ("raw_json 不是 JSON", "", { $0.rawJSON = "{broken" }),
            ("raw_json 不是对象", "", { $0.rawJSON = "[]" }),
            ("raw_json 缺 name", "/name", { $0.rawJSON = #"{"id":"s1"}"# }),
            ("raw_json 缺 headers", "/headers", { $0.rawJSON = self.makeRawWithoutHeaders() }),
        ]

        for item in cases {
            var bad = valid
            item.mutate(&bad)
            XCTAssertThrowsError(try repository.upsert(bad), "用例：\(item.name)") { error in
                assertValidationError(error, pointer: item.pointer)
            }
            XCTAssertEqual(try repository.count(), 0, "被拒绝的写入不应留下任何行（用例：\(item.name)）")
        }

        // 已有数据不被失败的更新破坏
        try repository.upsert(valid)
        var badUpdate = valid
        badUpdate.baseURL = "https://other.example.com"
        badUpdate.name = "新名字"
        badUpdate.updatedAt = 5000
        XCTAssertThrowsError(try repository.upsert(badUpdate)) { error in
            assertValidationError(error, pointer: "/name")
        }
        badUpdate.name = valid.name
        XCTAssertThrowsError(try repository.upsert(badUpdate)) { error in
            assertValidationError(error, pointer: "/baseUrl")
        }
        XCTAssertEqual(try repository.fetch(id: "s1"), valid, "失败的更新不得改动已有行")
        XCTAssertEqual(try repository.count(), 1)
    }

    /// 与默认 raw 相同，但去掉 `headers` 字段。
    private func makeRawWithoutHeaders() -> String {
        let raw = makeRawSourceJSON(id: "s1")
        return raw.replacingOccurrences(of: #","headers":{"Accept":"application/json"}"#, with: "")
    }

    // MARK: - 5. 批量 upsert：整批原子

    func testUpsertAllIsAtomic() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        try repository.upsert(makeBookSource(id: "s1"))

        let good = makeBookSource(id: "s2", name: "二号")
        var bad = makeBookSource(id: "s3", name: "三号")
        bad.searchURL = "https://other.example.com/s"

        XCTAssertThrowsError(try repository.upsertAll([good, bad])) { error in
            assertValidationError(error, pointer: "/searchUrl")
        }
        XCTAssertNil(try repository.fetch(id: "s2"), "整批回滚：前面的合法项也不得写入")
        XCTAssertEqual(try repository.count(), 1)

        // 空批次：直接返回空数组，不产生变更
        XCTAssertEqual(try repository.upsertAll([]).count, 0)
        XCTAssertEqual(try repository.count(), 1)

        // 全部合法：一次写入；同批重复 id 时后者覆盖前者，且保留首次写入的 created_at
        let first = makeBookSource(id: "s4", name: "四号-旧", createdAt: 100, updatedAt: 100)
        let second = makeBookSource(id: "s4", name: "四号-新", createdAt: 200, updatedAt: 200)
        let stored = try repository.upsertAll([first, second])
        XCTAssertEqual(stored.map { $0.id }, ["s4"])
        XCTAssertEqual(stored.first?.name, "四号-新")
        XCTAssertEqual(try repository.fetch(id: "s4")?.name, "四号-新")
        XCTAssertEqual(try repository.fetch(id: "s4")?.createdAt, 100)
        XCTAssertEqual(try repository.count(), 2)
    }

    // MARK: - 6. 启停：只改 enabled 与 updated_at

    func testSetEnabledOnlyTouchesEnabledAndUpdatedAt() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        let original = makeBookSource(id: "s1", createdAt: 1000, updatedAt: 1000)
        try repository.upsert(original)

        try repository.setEnabled(id: "s1", enabled: false, now: 2000)
        var expected = original
        expected.enabled = false
        expected.updatedAt = 2000
        XCTAssertEqual(try repository.fetch(id: "s1"), expected)
        XCTAssertEqual(try repository.fetch(id: "s1")?.rawJSON, original.rawJSON, "启停不重写 raw_json")

        try repository.setEnabled(id: "s1", enabled: true, now: 2500)
        expected.enabled = true
        expected.updatedAt = 2500
        XCTAssertEqual(try repository.fetch(id: "s1"), expected)

        XCTAssertThrowsError(try repository.setEnabled(id: "missing", enabled: false, now: 3000)) { error in
            assertNotFoundError(error, entity: "book_source", id: "missing")
        }
        XCTAssertEqual(try repository.count(), 1)
        XCTAssertEqual(try repository.fetch(id: "s1"), expected)
    }

    // MARK: - 7. 测试结果：只改三个测试字段，摘要截断

    func testRecordTestResultOnlyTouchesTestFieldsAndTruncatesSummary() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        let original = makeBookSource(id: "s1", enabled: false, createdAt: 1000, updatedAt: 1000)
        try repository.upsert(original)

        let longError = String(repeating: "错", count: 600)
        try repository.recordTestResult(id: "s1", passed: false, testedAt: 3000, errorSummary: longError)
        let failed = try repository.fetch(id: "s1")
        XCTAssertEqual(failed?.lastTestedAt, 3000)
        XCTAssertEqual(failed?.lastTestOK, false)
        XCTAssertEqual(failed?.lastError?.count, 500, "错误摘要截断到 500 字符")
        XCTAssertEqual(failed?.lastError, String(longError.prefix(500)))
        XCTAssertEqual(failed?.enabled, false, "测试不改启用状态")
        XCTAssertEqual(failed?.updatedAt, 1000, "测试不改 updated_at")
        XCTAssertEqual(failed?.rawJSON, original.rawJSON)
        XCTAssertEqual(failed?.headersJSON, original.headersJSON)
        XCTAssertEqual(failed?.rulesJSON, original.rulesJSON)

        try repository.recordTestResult(id: "s1", passed: true, testedAt: 4000, errorSummary: "应被忽略")
        let passed = try repository.fetch(id: "s1")
        XCTAssertEqual(passed?.lastTestedAt, 4000)
        XCTAssertEqual(passed?.lastTestOK, true)
        XCTAssertNil(passed?.lastError, "测试通过时 last_error 置空")
        XCTAssertEqual(passed?.updatedAt, 1000)
        XCTAssertEqual(passed?.enabled, false)

        XCTAssertThrowsError(try repository.recordTestResult(id: "missing", passed: true, testedAt: 5000)) { error in
            assertNotFoundError(error, entity: "book_source", id: "missing")
        }
        XCTAssertEqual(try repository.count(), 1)
    }

    // MARK: - 8. 排序、启停过滤与删除语义

    func testFetchOrderingEnabledFilterAndDelete() throws {
        let database = try AppDatabase.inMemory()
        let repository = makeRepository(database)
        try repository.upsert(makeBookSource(id: "zeta", name: "Beta", enabled: true, createdAt: 100, updatedAt: 100))
        try repository.upsert(makeBookSource(id: "alpha", name: "alpha", enabled: false, createdAt: 200, updatedAt: 200))
        try repository.upsert(makeBookSource(id: "mid", name: "Gamma", enabled: true, createdAt: 300, updatedAt: 300))

        XCTAssertEqual(try repository.fetchAll().map { $0.id }, ["alpha", "zeta", "mid"], "按名称不区分大小写升序")
        XCTAssertEqual(try repository.fetchEnabled().map { $0.id }, ["zeta", "mid"], "只返回已启用的书源")
        XCTAssertEqual(try repository.count(), 3)

        // 删除书源：书保留、source_id 由外键置空、source_name 快照保留
        let book = makeTestBook(id: "b1", sourceID: "zeta", sourceName: "Beta")
        try database.writer.write { db in
            var stored = book
            try stored.insert(db)
        }
        XCTAssertTrue(try repository.delete(id: "zeta"))
        XCTAssertFalse(try repository.delete(id: "zeta"), "删除不存在的书源返回 false")
        XCTAssertNil(try repository.fetch(id: "zeta"))
        XCTAssertEqual(try repository.count(), 2)

        try database.reader.read { db in
            let stored = try Book.fetchOne(db, key: "b1")
            XCTAssertNotNil(stored)
            XCTAssertNil(stored?.sourceID)
            XCTAssertEqual(stored?.sourceName, "Beta")
        }
    }
}
