import XCTest
import GRDB
@testable import NovelKit

/// 书源导入导出验收（M1 批次 4）。
/// 覆盖：单源/批量预览（全部失败项 + 完整 JSON Pointer）、批量包顶层结构校验、批内重复 id、
/// 冲突检测与“替换 / 取消”语义、单事务导入原子性与回滚、替换保留 created_at 并清空测试字段、
/// `enabled` 以列为准的导出、导出再导入往返一致。
final class SourceArchiveTests: XCTestCase {

    // MARK: - 辅助

    /// 以示例夹具为模板生成指定 id/name/enabled 的书源对象。
    private func sourceObject(
        id: String,
        name: String? = nil,
        enabled: Bool? = nil,
        _ mutate: ((inout [String: Any]) -> Void)? = nil
    ) throws -> [String: Any] {
        var object = try SourceTestSupport.exampleDictionary()
        object["id"] = id
        if let name { object["name"] = name }
        if let enabled { object["enabled"] = enabled }
        if let mutate { mutate(&object) }
        return object
    }

    private func batch(
        sources: [Any],
        format: Any = "novelreader.sources",
        version: Any = 1,
        exportedAt: Any = "2026-12-28T00:00:00Z"
    ) -> [String: Any] {
        ["format": format, "version": version, "exportedAt": exportedAt, "sources": sources]
    }

    private func batchText(sources: [Any]) throws -> String {
        try SourceTestSupport.jsonString(batch(sources: sources))
    }

    private func inspectBatch(
        _ package: [String: Any],
        existingIDs: Set<String> = []
    ) throws -> SourceImportPreview {
        SourceArchive.inspect(jsonText: try SourceTestSupport.jsonString(package), existingIDs: existingIDs)
    }

    private func parseObject(_ text: String) throws -> [String: Any] {
        let data = Data(text.utf8)
        let parsed = try JSONSerialization.jsonObject(with: data, options: [])
        guard let object = parsed as? [String: Any] else {
            throw NSError(domain: "SourceArchiveTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "不是 JSON 对象"])
        }
        return object
    }

    // MARK: - 1. 单源预览：通过 / 冲突

    func testInspectSingleSourceReturnsNormalizedSourceWithoutIssues() throws {
        let text = try SourceTestSupport.exampleJSON()
        let preview = SourceArchive.inspect(jsonText: text)

        XCTAssertFalse(preview.isBatch)
        XCTAssertTrue(preview.isValid)
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertFalse(preview.hasConflicts)
        XCTAssertTrue(preview.conflictingIDs.isEmpty)
        XCTAssertTrue(preview.duplicateIDs.isEmpty)
        XCTAssertEqual(preview.ids, ["example-public"])
        XCTAssertEqual(preview.sources.count, 1)

        let expected = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: text))
        XCTAssertEqual(preview.sources, [expected])

        // data 入口与文本入口结果一致
        let viaData = SourceArchive.inspect(data: Data(text.utf8))
        XCTAssertEqual(viaData, preview)

        // 与库中已有 id 冲突：不是校验错误，仍 isValid，等待用户确认“替换 / 取消”
        let conflicting = SourceArchive.inspect(jsonText: text, existingIDs: ["example-public", "someone-else"])
        XCTAssertTrue(conflicting.isValid)
        XCTAssertTrue(conflicting.hasConflicts)
        XCTAssertEqual(conflicting.conflictingIDs, ["example-public"])
        XCTAssertEqual(conflicting.sources, [expected])
    }

    // MARK: - 2. 单源失败：指针、id、语法错误与非对象根

    func testInspectSingleSourceReportsValidationIssueWithPointerAndID() throws {
        // 请求重试次数越界：指针相对单源根
        var badRetries = try SourceTestSupport.exampleDictionary()
        badRetries["request"] = ["timeoutSeconds": 15, "retries": 9, "minIntervalMs": 100]
        let first = SourceArchive.inspect(jsonText: try SourceTestSupport.jsonString(badRetries))
        XCTAssertFalse(first.isValid)
        XCTAssertFalse(first.isBatch)
        XCTAssertTrue(first.sources.isEmpty)
        XCTAssertEqual(first.issues.count, 1)
        let retriesIssue = try XCTUnwrap(first.issues.first)
        XCTAssertNil(retriesIssue.index)
        XCTAssertEqual(retriesIssue.id, "example-public")
        XCTAssertEqual(retriesIssue.pointer, "/request/retries")
        XCTAssertFalse(retriesIssue.message.isEmpty)

        // 未知字段
        var unknown = try SourceTestSupport.exampleDictionary()
        unknown["extra"] = true
        let second = SourceArchive.inspect(jsonText: try SourceTestSupport.jsonString(unknown))
        XCTAssertFalse(second.isValid)
        XCTAssertEqual(second.issues.count, 1)
        XCTAssertEqual(second.issues.first?.pointer, "/extra")
        XCTAssertEqual(second.issues.first?.id, "example-public")

        // 语法错误
        let syntax = SourceArchive.inspect(jsonText: "{ not json")
        XCTAssertFalse(syntax.isValid)
        XCTAssertFalse(syntax.isBatch)
        XCTAssertTrue(syntax.sources.isEmpty)
        XCTAssertEqual(syntax.issues.count, 1)
        XCTAssertNil(syntax.issues.first?.index)
        XCTAssertNil(syntax.issues.first?.id)
        XCTAssertEqual(syntax.issues.first?.pointer, "")
        XCTAssertTrue(syntax.issues.first?.message.contains("JSON 语法错误") ?? false)

        // 顶层不是对象
        for text in ["[]", "\"text\"", "42", "null"] {
            let preview = SourceArchive.inspect(jsonText: text)
            XCTAssertFalse(preview.isValid, "顶层非对象应被拒绝：\(text)")
            XCTAssertFalse(preview.isBatch)
            XCTAssertTrue(preview.sources.isEmpty)
            XCTAssertEqual(preview.issues.first?.pointer, "")
            XCTAssertTrue(preview.issues.first?.message.contains("必须是 JSON 对象") ?? false)
        }
    }

    // MARK: - 3. 批量导出往返：id 升序、规范化结果一致

    func testExportAllRoundTripsAndSortsSourcesByIDAscending() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        let exampleText = try SourceTestSupport.exampleJSON()
        let examplePrepared = try SourceNormalizer.prepare(jsonText: exampleText, now: 100)
        let otherText = try SourceTestSupport.jsonString(try sourceObject(id: "another-source", name: "另一书源", enabled: false))
        let otherPrepared = try SourceNormalizer.prepare(jsonText: otherText, now: 200)
        try repository.upsert(examplePrepared)
        try repository.upsert(otherPrepared)

        let exportedAt = "2026-12-28T00:00:00Z"
        let exported = try repository.exportAllJSON(exportedAt: exportedAt)

        // 顶层结构：键排序、批量包格式
        XCTAssertTrue(exported.hasPrefix(#"{"exportedAt":"2026-12-28T00:00:00Z","format":"novelreader.sources","sources":["#))
        XCTAssertTrue(exported.hasSuffix(#"],"version":1}"#))

        // sources 按 id 升序，且与传入顺序无关
        let firstRange = try XCTUnwrap(exported.range(of: #""id":"another-source""#))
        let secondRange = try XCTUnwrap(exported.range(of: #""id":"example-public""#))
        XCTAssertLessThan(firstRange.lowerBound, secondRange.lowerBound)
        XCTAssertEqual(exported, try SourceArchive.exportAll([otherPrepared, examplePrepared], exportedAt: exportedAt))
        XCTAssertEqual(exported, try SourceArchive.exportAll([examplePrepared, otherPrepared], exportedAt: exportedAt))

        // 再导入：通过校验、顺序一致、规范化结果与原始文档一致（往返）
        let preview = SourceArchive.inspect(jsonText: exported)
        XCTAssertTrue(preview.isBatch)
        XCTAssertTrue(preview.isValid)
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertTrue(preview.conflictingIDs.isEmpty)
        XCTAssertEqual(preview.ids, ["another-source", "example-public"])
        XCTAssertEqual(preview.sources.count, 2)
        XCTAssertEqual(preview.sources.first, try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: otherText)))
        XCTAssertEqual(
            preview.sources.dropFirst().first,
            try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: exampleText))
        )

        // 导出内容里的 enabled 与各自列值一致
        XCTAssertTrue(exported.contains(#""enabled":false"#))
        XCTAssertTrue(exported.contains(#""enabled":true"#))

        // 导入到空库：两条均新增
        let target = try AppDatabase.inMemory()
        let targetRepository = BookSourceRepository(writer: target.writer)
        let targetPreview = try targetRepository.previewImport(jsonText: exported)
        let result = try targetRepository.importSources(from: targetPreview, replaceExisting: false, now: 300)
        XCTAssertEqual(result.insertedIDs, ["another-source", "example-public"])
        XCTAssertTrue(result.replacedIDs.isEmpty)
        XCTAssertEqual(result.imported.map { $0.id }, ["another-source", "example-public"])
        // 往返后规范化 JSON 列逐字节一致
        let storedOther = try XCTUnwrap(try targetRepository.fetch(id: "another-source"))
        XCTAssertEqual(storedOther.rawJSON, try SourceArchive.exportSingle(otherPrepared))
        XCTAssertEqual(storedOther.requestJSON, otherPrepared.requestJSON)
        XCTAssertFalse(storedOther.enabled)
        let storedExample = try XCTUnwrap(try targetRepository.fetch(id: "example-public"))
        XCTAssertEqual(storedExample.rawJSON, try SourceArchive.exportSingle(examplePrepared))
        XCTAssertTrue(storedExample.enabled)
    }

    // MARK: - 4. 导出时 enabled 以列为准

    func testExportUsesEnabledColumnWhileStoredRawJSONKeepsDocumentValue() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        let prepared = try SourceNormalizer.prepare(jsonText: try SourceTestSupport.exampleJSON(), now: 100)
        try repository.upsert(prepared)
        try repository.setEnabled(id: "example-public", enabled: false, now: 150)
        let stored = try XCTUnwrap(try repository.fetch(id: "example-public"))
        XCTAssertTrue(stored.rawJSON.contains(#""enabled":true"#), "启停不改写 raw_json")

        let single = try repository.exportJSON(id: "example-public")
        XCTAssertEqual(single, try SourceArchive.exportSingle(stored))
        XCTAssertEqual(try parseObject(single)["enabled"] as? Bool, false, "单源导出以列为准")
        XCTAssertTrue(single.hasPrefix(#"{"baseUrl":"https://books.example.com""#), "单源导出是规范化后的单源对象（键排序）")
        XCTAssertFalse(single.contains("novelreader.sources"))

        let batchText = try repository.exportAllJSON(exportedAt: "2026-12-28T00:00:00Z")
        let preview = SourceArchive.inspect(jsonText: batchText)
        XCTAssertTrue(preview.isValid)
        XCTAssertEqual(preview.sources.count, 1)
        XCTAssertEqual(preview.sources.first?.document.enabled, false)

        // 反向：文档 enabled=false，列被启用后导出 enabled=true
        let docDisabledText = try SourceTestSupport.jsonString(try sourceObject(id: "doc-disabled", enabled: false))
        var edited = try SourceNormalizer.prepare(jsonText: docDisabledText, now: 10)
        edited.enabled = true
        edited.updatedAt = 20
        try repository.upsert(edited)
        let exported = try repository.exportJSON(id: "doc-disabled")
        XCTAssertEqual(try parseObject(exported)["enabled"] as? Bool, true)
        XCTAssertFalse(exported.contains(#""enabled":false"#))
        // 库内 raw_json 仍是文档原值，未被导出/编辑污染
        XCTAssertEqual(try repository.fetch(id: "doc-disabled")?.rawJSON, try SourceNormalizer.prepare(jsonText: docDisabledText, now: 10).rawJSON)
    }

    // MARK: - 5. 导出失败路径

    func testExportRejectsEmptyListInvalidTimestampAndBrokenRecords() throws {
        let prepared = try SourceNormalizer.prepare(jsonText: try SourceTestSupport.exampleJSON(), now: 100)

        XCTAssertThrowsError(try SourceArchive.exportAll([], exportedAt: "2026-12-28T00:00:00Z")) { error in
            assertValidationError(error, pointer: "/sources")
        }
        XCTAssertThrowsError(try SourceArchive.exportAll([prepared], exportedAt: "2026-12-28 00:00:00")) { error in
            assertValidationError(error, pointer: "/exportedAt")
        }
        XCTAssertThrowsError(try SourceArchive.exportAll([prepared, prepared], exportedAt: "2026-12-28T00:00:00Z")) { error in
            assertValidationError(error, pointer: "/sources")
        }

        // 时间戳：生成器输出 UTC Z 形式；带小数秒与时区偏移的 RFC 3339 也接受
        XCTAssertEqual(SourceArchive.exportedAtString(from: Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00Z")
        XCTAssertNoThrow(try SourceArchive.exportAll([prepared], exportedAt: "2026-12-28T00:00:00.250Z"))
        XCTAssertNoThrow(try SourceArchive.exportAll([prepared], exportedAt: "2026-12-28T08:00:00+08:00"))

        // raw_json 损坏
        var broken = prepared
        broken.rawJSON = "{"
        XCTAssertThrowsError(try SourceArchive.exportSingle(broken)) { error in
            assertValidationError(error, pointer: "")
        }

        // raw_json 的 id 与记录 id 不一致
        let other = try SourceNormalizer.prepare(
            jsonText: try SourceTestSupport.jsonString(try sourceObject(id: "other-source")),
            now: 1
        )
        var mismatched = prepared
        mismatched.rawJSON = other.rawJSON
        XCTAssertThrowsError(try SourceArchive.exportSingle(mismatched)) { error in
            assertValidationError(error, pointer: "/id")
        }

        // 仓储层：不存在的书源 / 空库全部导出
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        XCTAssertThrowsError(try repository.exportJSON(id: "missing-source")) { error in
            assertNotFoundError(error, entity: "book_source", id: "missing-source")
        }
        XCTAssertThrowsError(try repository.exportAllJSON(exportedAt: "2026-12-28T00:00:00Z")) { error in
            assertValidationError(error, pointer: "/sources")
        }
    }

    // MARK: - 6. 批量包：一次报告所有失败项

    func testInspectBatchReportsAllFailingItemsWithFullPointersAndKeepsValidOnes() throws {
        let good = try sourceObject(id: "good-one", name: "可用书源")
        var badRetries = try sourceObject(id: "bad-retries", name: "坏重试书源")
        badRetries["request"] = ["timeoutSeconds": 15, "retries": 9, "minIntervalMs": 100]
        var badHTTP = try sourceObject(id: "bad-http", name: "坏协议书源")
        badHTTP["searchUrl"] = "http://books.example.com/api/search?q={{keyword}}"
        var missingID = try sourceObject(id: "whatever", name: "缺标识书源")
        missingID.removeValue(forKey: "id")

        let preview = try inspectBatch(batch(sources: [good, badRetries, badHTTP, missingID, "oops"]))
        XCTAssertTrue(preview.isBatch)
        XCTAssertFalse(preview.isValid)
        XCTAssertEqual(preview.ids, ["good-one"], "只保留通过校验并规范化的条目")
        XCTAssertEqual(preview.sources.count, 1)
        XCTAssertEqual(preview.issues.count, 4, "所有失败项都要报告")
        XCTAssertEqual(preview.issues.map { $0.index }, [1, 2, 3, 4], "按条目下标递增")

        let byPointer = Dictionary(uniqueKeysWithValues: preview.issues.map { ($0.pointer, $0) })
        XCTAssertEqual(byPointer["/sources/1/request/retries"]?.index, 1)
        XCTAssertEqual(byPointer["/sources/1/request/retries"]?.id, "bad-retries")
        XCTAssertEqual(byPointer["/sources/2/searchUrl"]?.index, 2)
        XCTAssertEqual(byPointer["/sources/2/searchUrl"]?.id, "bad-http")
        XCTAssertEqual(byPointer["/sources/3/id"]?.index, 3)
        XCTAssertNil(byPointer["/sources/3/id"]?.id, "缺少 id 时读不到声明 id")
        XCTAssertEqual(byPointer["/sources/4"]?.index, 4)
        XCTAssertNil(byPointer["/sources/4"]?.id)
        XCTAssertTrue(byPointer["/sources/4"]?.message.contains("必须是 JSON 对象") ?? false)
        XCTAssertNil(byPointer["/sources/0/request/retries"])

        // 无效预览交给仓储：抛第一条失败项的指针，库不产生任何变更
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        XCTAssertThrowsError(try repository.importSources(from: preview, replaceExisting: true, now: 10)) { error in
            assertValidationError(error, pointer: "/sources/1/request/retries")
        }
        XCTAssertEqual(try repository.count(), 0)
        XCTAssertTrue(try repository.allIDs().isEmpty)
    }

    // MARK: - 7. 批量包顶层结构

    func testInspectBatchRejectsBadEnvelopeFields() throws {
        let good = try sourceObject(id: "good-one", name: "可用书源")

        var wrongFormat = batch(sources: [good]); wrongFormat["format"] = "other.format"
        var formatType = batch(sources: [good]); formatType["format"] = 1
        var wrongVersion = batch(sources: [good]); wrongVersion["version"] = 2
        var versionType = batch(sources: [good]); versionType["version"] = "1"
        var fractionalVersion = batch(sources: [good]); fractionalVersion["version"] = 1.5
        var badTime = batch(sources: [good]); badTime["exportedAt"] = "2026-12-28 00:00:00"
        var timeType = batch(sources: [good]); timeType["exportedAt"] = 1_735_344_000
        var unknownKey = batch(sources: [good]); unknownKey["note"] = "hi"
        var missingVersion = batch(sources: [good]); missingVersion.removeValue(forKey: "version")
        var missingSources = batch(sources: [good]); missingSources.removeValue(forKey: "sources")
        var sourcesType = batch(sources: [good]); sourcesType["sources"] = good
        var emptySources = batch(sources: [good]); emptySources["sources"] = [Any]()

        func firstIssue(_ package: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws -> SourceImportIssue {
            let preview = try inspectBatch(package)
            XCTAssertTrue(preview.isBatch, file: file, line: line)
            XCTAssertFalse(preview.isValid, file: file, line: line)
            XCTAssertTrue(preview.sources.isEmpty, file: file, line: line)
            XCTAssertNil(preview.issues.first?.index, file: file, line: line)
            return try XCTUnwrap(preview.issues.first, file: file, line: line)
        }

        var issue = try firstIssue(wrongFormat)
        XCTAssertEqual(issue.pointer, "/format")
        XCTAssertTrue(issue.message.contains("novelreader.sources"))
        XCTAssertEqual(try firstIssue(formatType).pointer, "/format")
        issue = try firstIssue(wrongVersion)
        XCTAssertEqual(issue.pointer, "/version")
        XCTAssertTrue(issue.message.contains("2"))
        XCTAssertEqual(try firstIssue(versionType).pointer, "/version")
        XCTAssertEqual(try firstIssue(fractionalVersion).pointer, "/version")
        XCTAssertEqual(try firstIssue(badTime).pointer, "/exportedAt")
        XCTAssertEqual(try firstIssue(timeType).pointer, "/exportedAt")
        XCTAssertEqual(try firstIssue(unknownKey).pointer, "/note")

        issue = try firstIssue(missingVersion)
        XCTAssertEqual(issue.pointer, "/version")
        XCTAssertTrue(issue.message.contains("缺少必填字段"))
        issue = try firstIssue(missingSources)
        XCTAssertEqual(issue.pointer, "/sources")
        XCTAssertTrue(issue.message.contains("缺少必填字段"))
        issue = try firstIssue(sourcesType)
        XCTAssertEqual(issue.pointer, "/sources")
        XCTAssertTrue(issue.message.contains("必须是数组"))
        issue = try firstIssue(emptySources)
        XCTAssertEqual(issue.pointer, "/sources")
        XCTAssertTrue(issue.message.contains("不能为空"))

        // 合法的边界：带小数秒与带时区偏移的 exportedAt 均可
        var fractional = batch(sources: [good]); fractional["exportedAt"] = "2026-12-28T00:00:00.250Z"
        var offset = batch(sources: [good]); offset["exportedAt"] = "2026-12-28T08:00:00+08:00"
        XCTAssertTrue(try inspectBatch(fractional).isValid)
        XCTAssertTrue(try inspectBatch(offset).isValid)
    }

    // MARK: - 8. 批内重复 id

    func testInspectBatchDetectsDuplicateIDsAsIssues() throws {
        let first = try sourceObject(id: "dup-source", name: "第一份书源")
        let second = try sourceObject(id: "dup-source", name: "第二份书源")
        let preview = try inspectBatch(batch(sources: [first, second]), existingIDs: ["dup-source"])

        XCTAssertFalse(preview.isValid)
        XCTAssertEqual(preview.duplicateIDs, ["dup-source"])
        XCTAssertEqual(preview.conflictingIDs, ["dup-source"], "仅就通过校验的唯一 id 报告冲突")
        XCTAssertEqual(preview.ids, ["dup-source", "dup-source"])
        XCTAssertEqual(preview.issues.count, 1)
        let issue = try XCTUnwrap(preview.issues.first)
        XCTAssertEqual(issue.index, 1)
        XCTAssertEqual(issue.id, "dup-source")
        XCTAssertEqual(issue.pointer, "/sources/1/id")
        XCTAssertTrue(issue.message.contains("重复"))

        // 三个同 id：第 2、3 项各报一条；库中没有该 id 时不算冲突
        let third = try sourceObject(id: "dup-source", name: "第三份书源")
        let triple = try inspectBatch(batch(sources: [first, second, third]))
        XCTAssertEqual(triple.issues.map { $0.index }, [1, 2])
        XCTAssertEqual(triple.duplicateIDs, ["dup-source"])
        XCTAssertTrue(triple.conflictingIDs.isEmpty)

        // 批内重复不可导入：仓储拒绝且不写库
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)
        XCTAssertThrowsError(try repository.importSources(from: triple, replaceExisting: true, now: 1)) { error in
            assertValidationError(error, pointer: "/sources/1/id")
        }
        XCTAssertEqual(try repository.count(), 0)
    }

    // MARK: - 9. 冲突策略与替换语义（联调仓储）

    func testImportSourcesHonorsConflictPolicyAndReplacesExisting() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        // 库中已有 example-public（旧名字、已启用、已有测试结果）
        let oldText = try SourceTestSupport.jsonString(try sourceObject(id: "example-public", name: "旧书源名"))
        let oldPrepared = try SourceNormalizer.prepare(jsonText: oldText, now: 100)
        try repository.upsert(oldPrepared)
        try repository.recordTestResult(id: "example-public", passed: true, testedAt: 120)
        XCTAssertEqual(try repository.allIDs(), ["example-public"])

        // 批量导入：替换 example-public（新名字、enabled=false）+ 新增 second-source
        let replacement = try sourceObject(id: "example-public", name: "新书源名", enabled: false)
        let addition = try sourceObject(id: "second-source", name: "新增书源")
        let text = try batchText(sources: [replacement, addition])

        let preview = try repository.previewImport(jsonText: text)
        XCTAssertTrue(preview.isBatch)
        XCTAssertTrue(preview.isValid)
        XCTAssertTrue(preview.issues.isEmpty)
        XCTAssertEqual(preview.ids, ["example-public", "second-source"])
        XCTAssertEqual(preview.conflictingIDs, ["example-public"])
        XCTAssertTrue(preview.hasConflicts)

        // 用户取消（replaceExisting=false）：拒绝、指针指向第一个冲突条目、库完全不变
        XCTAssertThrowsError(try repository.importSources(from: preview, replaceExisting: false, now: 500)) { error in
            assertValidationError(error, pointer: "/sources/0/id")
        }
        XCTAssertEqual(try repository.count(), 1)
        let untouched = try XCTUnwrap(try repository.fetch(id: "example-public"))
        XCTAssertEqual(untouched.name, "旧书源名")
        XCTAssertEqual(untouched.updatedAt, 100)
        XCTAssertEqual(untouched.lastTestedAt, 120)
        XCTAssertTrue(untouched.enabled)
        XCTAssertNil(try repository.fetch(id: "second-source"))

        // 用户确认替换（replaceExisting=true）：写入整批
        let result = try repository.importSources(from: preview, replaceExisting: true, now: 500)
        XCTAssertEqual(result.imported.map { $0.id }, ["example-public", "second-source"])
        XCTAssertEqual(result.replacedIDs, ["example-public"])
        XCTAssertEqual(result.insertedIDs, ["second-source"])
        XCTAssertEqual(try repository.count(), 2)

        let replaced = try XCTUnwrap(try repository.fetch(id: "example-public"))
        XCTAssertEqual(replaced, result.imported[0])
        XCTAssertEqual(replaced.name, "新书源名")
        XCTAssertFalse(replaced.enabled, "替换后开关取导入文档")
        XCTAssertEqual(replaced.createdAt, 100, "替换保留原 created_at")
        XCTAssertEqual(replaced.updatedAt, 500)
        XCTAssertNil(replaced.lastTestedAt, "替换后需重新测试")
        XCTAssertNil(replaced.lastTestOK)
        XCTAssertNil(replaced.lastError)
        let expectedReplacement = try SourceNormalizer.normalize(try SourceValidator.validate(jsonText: try SourceTestSupport.jsonString(replacement)))
        XCTAssertEqual(replaced.rawJSON, expectedReplacement.rawJSON)
        XCTAssertEqual(replaced.requestJSON, expectedReplacement.requestJSON)

        let inserted = try XCTUnwrap(try repository.fetch(id: "second-source"))
        XCTAssertEqual(inserted, result.imported[1])
        XCTAssertEqual(inserted.createdAt, 500)
        XCTAssertEqual(inserted.updatedAt, 500)
        XCTAssertTrue(inserted.enabled)

        // 再次预览：两个 id 都成为冲突（仍 isValid，等待确认）
        let secondPreview = try repository.previewImport(jsonText: text)
        XCTAssertTrue(secondPreview.isValid)
        XCTAssertEqual(secondPreview.conflictingIDs, ["example-public", "second-source"])
    }

    // MARK: - 10. 单事务原子性：任一写入失败整批回滚

    func testImportSourcesRollsBackWholeBatchWhenAWriteFails() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        let first = try sourceObject(id: "first-source", name: "第一书源")
        let second = try sourceObject(id: "second-source", name: "第二书源")
        let preview = try repository.previewImport(jsonText: try batchText(sources: [first, second]))
        XCTAssertTrue(preview.isValid)

        // 新增路径：第二条 INSERT 失败 → 第一条也不落库
        try database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_insert BEFORE INSERT ON book_source
                WHEN NEW.id = 'second-source'
                BEGIN
                    SELECT RAISE(ABORT, 'boom');
                END;
                """)
        }
        XCTAssertThrowsError(try repository.importSources(from: preview, replaceExisting: true, now: 10)) { error in
            assertConstraintStorageError(error)
        }
        XCTAssertEqual(try repository.count(), 0)
        XCTAssertTrue(try repository.allIDs().isEmpty)

        // 去掉触发器后正常导入
        try database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_second_insert") }
        let firstImport = try repository.importSources(from: preview, replaceExisting: true, now: 10)
        XCTAssertEqual(firstImport.insertedIDs, ["first-source", "second-source"])
        XCTAssertEqual(try repository.count(), 2)

        // 替换路径：批量替换两条，第二条 UPDATE 失败 → 第一条替换也被回滚
        let editedFirst = try sourceObject(id: "first-source", name: "改名第一")
        let editedSecond = try sourceObject(id: "second-source", name: "改名第二")
        let editPreview = try repository.previewImport(jsonText: try batchText(sources: [editedFirst, editedSecond]))
        XCTAssertTrue(editPreview.isValid)
        XCTAssertEqual(editPreview.conflictingIDs, ["first-source", "second-source"])
        try database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_update BEFORE UPDATE ON book_source
                WHEN NEW.id = 'second-source'
                BEGIN
                    SELECT RAISE(ABORT, 'boom');
                END;
                """)
        }
        XCTAssertThrowsError(try repository.importSources(from: editPreview, replaceExisting: true, now: 900)) { error in
            assertConstraintStorageError(error)
        }
        let unchangedFirst = try XCTUnwrap(try repository.fetch(id: "first-source"))
        XCTAssertEqual(unchangedFirst.name, "第一书源", "整批回滚：第一条的替换也被撤销")
        XCTAssertEqual(unchangedFirst.updatedAt, 10)
        let unchangedSecond = try XCTUnwrap(try repository.fetch(id: "second-source"))
        XCTAssertEqual(unchangedSecond.name, "第二书源")
        XCTAssertEqual(unchangedSecond.updatedAt, 10)

        // 去掉触发器后替换成功，created_at 保持首次导入时间
        try database.writer.write { db in try db.execute(sql: "DROP TRIGGER fail_second_update") }
        let editResult = try repository.importSources(from: editPreview, replaceExisting: true, now: 900)
        XCTAssertEqual(editResult.replacedIDs, ["first-source", "second-source"])
        XCTAssertTrue(editResult.insertedIDs.isEmpty)
        XCTAssertEqual(try repository.fetch(id: "first-source")?.name, "改名第一")
        XCTAssertEqual(try repository.fetch(id: "second-source")?.name, "改名第二")
        XCTAssertEqual(try repository.fetch(id: "first-source")?.createdAt, 10)
        XCTAssertEqual(try repository.fetch(id: "second-source")?.createdAt, 10)
        XCTAssertEqual(try repository.fetch(id: "first-source")?.updatedAt, 900)
    }

    // MARK: - 11. 无效预览 / 空预览不写库

    func testImportSourcesRejectsInvalidOrEmptyPreviewWithoutWriting() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        // 无效预览（第一项有效、第二项协议非法）
        let good = try sourceObject(id: "good-one", name: "好书源")
        var bad = try sourceObject(id: "bad-http", name: "坏协议书源")
        bad["searchUrl"] = "http://books.example.com/search?q={{keyword}}"
        let badPreview = try repository.previewImport(jsonText: try batchText(sources: [good, bad]))
        XCTAssertFalse(badPreview.isValid)
        XCTAssertEqual(badPreview.ids, ["good-one"])
        XCTAssertThrowsError(try repository.importSources(from: badPreview, replaceExisting: true, now: 1)) { error in
            assertValidationError(error, pointer: "/sources/1/searchUrl")
        }
        XCTAssertEqual(try repository.count(), 0)

        // 人为构造的空预览（无失败项但没有条目）
        let emptyBatch = SourceImportPreview(isBatch: true, sources: [], issues: [], conflictingIDs: [], duplicateIDs: [])
        XCTAssertTrue(emptyBatch.isValid)
        XCTAssertThrowsError(try repository.importSources(from: emptyBatch, replaceExisting: true, now: 1)) { error in
            assertValidationError(error, pointer: "/sources")
        }
        let emptySingle = SourceImportPreview(isBatch: false, sources: [], issues: [], conflictingIDs: [], duplicateIDs: [])
        XCTAssertThrowsError(try repository.importSources(from: emptySingle, replaceExisting: true, now: 1)) { error in
            assertValidationError(error, pointer: "")
        }
        XCTAssertEqual(try repository.count(), 0)
    }

    // MARK: - 12. 单源导入（缺省 request）与导出往返

    func testSingleSourceImportFromMinimalDocumentStoresDefaultsAndExportsRoundTrip() throws {
        let database = try AppDatabase.inMemory()
        let repository = BookSourceRepository(writer: database.writer)

        var minimal = try SourceTestSupport.exampleDictionary()
        minimal.removeValue(forKey: "request")
        minimal.removeValue(forKey: "queryCharset")
        let minimalText = try SourceTestSupport.jsonString(minimal)

        let preview = try repository.previewImport(jsonText: minimalText)
        XCTAssertFalse(preview.isBatch)
        XCTAssertTrue(preview.isValid)
        XCTAssertFalse(preview.hasConflicts)
        XCTAssertEqual(preview.ids, ["example-public"])
        XCTAssertEqual(preview.sources.count, 1)

        let result = try repository.importSources(from: preview, replaceExisting: false, now: 42)
        XCTAssertEqual(result.insertedIDs, ["example-public"])
        XCTAssertTrue(result.replacedIDs.isEmpty)
        XCTAssertEqual(result.imported.count, 1)

        let stored = try XCTUnwrap(try repository.fetch(id: "example-public"))
        XCTAssertEqual(stored, result.imported[0])
        XCTAssertEqual(stored.requestJSON, #"{"minIntervalMs":1000,"retries":1,"timeoutSeconds":15}"#)
        XCTAssertNil(stored.queryCharset)
        XCTAssertEqual(stored.createdAt, 42)
        XCTAssertEqual(stored.updatedAt, 42)
        XCTAssertTrue(stored.enabled)
        XCTAssertNil(stored.lastTestedAt)

        // 单源导出 = 规范化后的单源对象；再次解析得到同样的规范化结果并识别为冲突
        let exported = try repository.exportJSON(id: "example-public")
        XCTAssertEqual(exported, preview.sources[0].rawJSON)
        let reimported = SourceArchive.inspect(jsonText: exported)
        XCTAssertFalse(reimported.isBatch)
        XCTAssertTrue(reimported.isValid)
        XCTAssertEqual(reimported.sources, preview.sources)

        let secondPreview = try repository.previewImport(jsonText: exported)
        XCTAssertTrue(secondPreview.isValid)
        XCTAssertEqual(secondPreview.conflictingIDs, ["example-public"])

        // data 入口与文本入口一致
        let viaData = try repository.previewImport(data: Data(minimalText.utf8))
        XCTAssertEqual(viaData, secondPreview)

        // 单源冲突取消：指针为 /id
        XCTAssertThrowsError(try repository.importSources(from: secondPreview, replaceExisting: false, now: 50)) { error in
            assertValidationError(error, pointer: "/id")
        }
        XCTAssertEqual(try repository.fetch(id: "example-public")?.updatedAt, 42)
    }
}
