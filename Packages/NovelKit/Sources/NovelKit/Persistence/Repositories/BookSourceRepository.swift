import Foundation
import GRDB

/// 书源仓储（设计方案 2.3 / 3.7）：书源的查询、写入、启停、测试结果记录与删除。
///
/// 关键不变量：`headers_json` / `request_json` / `rules_json` 三个 JSON 列与派生列
/// （`id` / `name` / `schema_version` / `charset` / `query_charset` / `base_url` / `search_url`）
/// 必须与 `raw_json` 表达同一份书源文档。`upsert` 在写入前逐项核对，并在**单个事务**内写完全部列；
/// 任一项不一致或任一约束失败，整条记录不会发生任何变更。
///
/// `enabled` 是独立的运行时开关列：与 `raw_json` 里的 `enabled` 无关，启停只走 `setEnabled`，
/// 不重写 `raw_json`；导出时以列为准（批次 4 实现）。编辑保存时应传入当前开关状态，避免把开关重置为文档里的旧值。
public struct BookSourceRepository: Sendable {

    private let writer: any DatabaseWriter

    public init(writer: any DatabaseWriter) {
        self.writer = writer
    }

    // MARK: - 查询

    public func fetch(id: String) throws -> BookSource? {
        do {
            let writer = self.writer
            return try writer.read { db in
                try BookSource.fetchOne(db, key: id)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.fetch", error)
        }
    }

    /// 全部书源：按名称不区分大小写升序、`id` 升序（列表页稳定顺序）。
    public func fetchAll() throws -> [BookSource] {
        do {
            let writer = self.writer
            return try writer.read { db in
                try BookSource.fetchAll(db, sql: """
                    SELECT * FROM book_source
                    ORDER BY name COLLATE NOCASE ASC, id ASC
                    """)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.fetchAll", error)
        }
    }

    /// 已启用的书源（参与聚合搜索）：顺序同 `fetchAll`。
    public func fetchEnabled() throws -> [BookSource] {
        do {
            let writer = self.writer
            return try writer.read { db in
                try BookSource.fetchAll(db, sql: """
                    SELECT * FROM book_source
                    WHERE enabled = 1
                    ORDER BY name COLLATE NOCASE ASC, id ASC
                    """)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.fetchEnabled", error)
        }
    }

    public func count() throws -> Int {
        do {
            let writer = self.writer
            return try writer.read { db in
                try BookSource.fetchCount(db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.count", error)
        }
    }

    // MARK: - 写入

    /// 新增或更新一个书源（按主键 `id`），返回实际落库的记录。
    ///
    /// 写入前校验（失败抛 `.validation`，`pointer` 指向 `raw_json` 中的对应字段）：
    /// 1. `headers_json` / `request_json` / `rules_json` / `raw_json` 都是合法 JSON 对象；
    /// 2. `raw_json` 的 `id` / `name` / `schemaVersion` / `charset` / `queryCharset` / `baseUrl` / `searchUrl`
    ///    与记录字段一致（`enabled` 是独立开关列，不参与核对）；
    /// 3. `headers_json`、`rules_json` 分别与 `raw_json` 的 `headers`、`rules` 语义相等（键顺序与空白无关）；
    /// 4. `request_json` 等于对 `raw_json` 的 `request`（可缺省）补齐缺省值后的对象：
    ///    `timeoutSeconds=15`、`retries=1`、`minIntervalMs=1000`，`userAgent` 仅在给出时保留
    ///    （缺省常量来自 `SourceRequestDefaults`，与批次 3 的 `SourceNormalizer` 共用同一组常量）。
    ///
    /// 更新已有书源时保留库中原 `created_at`，其余列（含 `last_tested_at` / `last_test_ok` / `last_error`）一律以入参为准。
    @discardableResult
    public func upsert(_ source: BookSource) throws -> BookSource {
        do {
            let checked = try BookSourceColumnCheck.validated(source)
            let writer = self.writer
            return try writer.write { db -> BookSource in
                try Self.writeUpsert(checked, in: db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.upsert", error)
        }
    }

    /// 在一个事务内批量新增/更新（批量导入用）：任一项校验失败或写入失败，整批回滚、不产生任何变更。
    /// `sources` 为空时直接返回空数组。同一批内出现重复 `id` 时，按出现顺序逐条写入（后者覆盖前者，
    /// 且保留首次写入时的 `created_at`）；返回值按 `id` 首次出现的顺序去重，每个 id 只给出最终落库的那一行。
    @discardableResult
    public func upsertAll(_ sources: [BookSource]) throws -> [BookSource] {
        guard !sources.isEmpty else { return [] }
        do {
            let checked = try sources.map { try BookSourceColumnCheck.validated($0) }
            let writer = self.writer
            return try writer.write { db -> [BookSource] in
                var order: [String] = []
                var latest: [String: BookSource] = [:]
                for source in checked {
                    let stored = try Self.writeUpsert(source, in: db)
                    if latest[source.id] == nil {
                        order.append(source.id)
                    }
                    latest[source.id] = stored
                }
                return order.compactMap { latest[$0] }
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.upsertAll", error)
        }
    }

    /// 启用/禁用书源：只改 `enabled` 与 `updated_at`，不动其它列（含 `raw_json`）；书源不存在时抛 `.notFound`。
    public func setEnabled(id: String, enabled: Bool, now: Double) throws {
        do {
            let writer = self.writer
            try writer.write { db in
                guard var source = try BookSource.fetchOne(db, key: id) else {
                    throw AppError.notFound(entity: "book_source", id: id)
                }
                source.enabled = enabled
                source.updatedAt = now
                try source.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.setEnabled", error)
        }
    }

    /// 记录一次书源测试结果：只改 `last_tested_at` / `last_test_ok` / `last_error`，
    /// 不动 `enabled` 与 `updated_at`（测试不是编辑）。测试通过时 `last_error` 一律置 NULL；
    /// 未通过时 `errorSummary` 截断到 500 字符。书源不存在时抛 `.notFound`。
    public func recordTestResult(id: String, passed: Bool, testedAt: Double, errorSummary: String? = nil) throws {
        let summary: String? = passed ? nil : SummaryText.truncated(errorSummary)
        do {
            let writer = self.writer
            try writer.write { db in
                guard var source = try BookSource.fetchOne(db, key: id) else {
                    throw AppError.notFound(entity: "book_source", id: id)
                }
                source.lastTestedAt = testedAt
                source.lastTestOK = passed
                source.lastError = summary
                try source.save(db)
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.recordTestResult", error)
        }
    }

    /// 删除书源；返回是否确实删除了行。已加入书架的书保留，`source_id` 由外键置 NULL、`source_name` 快照不变。
    @discardableResult
    public func delete(id: String) throws -> Bool {
        do {
            let writer = self.writer
            return try writer.write { db -> Bool in
                guard try Self.exists(id: id, in: db) else { return false }
                try db.execute(sql: "DELETE FROM book_source WHERE id = ?", arguments: [id])
                return true
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.delete", error)
        }
    }

    // MARK: - 导入 / 导出（批次 4）

    /// 库中全部书源 id（导入预览检测冲突用）。
    public func allIDs() throws -> Set<String> {
        do {
            let writer = self.writer
            return try writer.read { db in
                Set(try String.fetchAll(db, sql: "SELECT id FROM book_source"))
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.allIDs", error)
        }
    }

    /// 解析 + 校验 + 冲突检测（只读，不写库）。
    ///
    /// - `issues`：全部失败项与 JSON Pointer（批量包中任一项失败则整批不可导入）；
    /// - `conflictingIDs`：与库中已有书源同 id 的条目，需界面提示“替换 / 取消”；
    /// - 读取已有 id 失败等存储错误才会抛出。
    public func previewImport(
        data: Data,
        policy: SourceValidationPolicy = .strictHTTPS
    ) throws -> SourceImportPreview {
        let existingIDs = try allIDs()
        return SourceArchive.inspect(data: data, existingIDs: existingIDs, policy: policy)
    }

    /// 解析 + 校验 + 冲突检测（同 `previewImport(data:policy:)`）。
    public func previewImport(
        jsonText: String,
        policy: SourceValidationPolicy = .strictHTTPS
    ) throws -> SourceImportPreview {
        let existingIDs = try allIDs()
        return SourceArchive.inspect(jsonText: jsonText, existingIDs: existingIDs, policy: policy)
    }

    /// 把预览通过的一批书源在**单个事务**内写入（新增或确认替换）。
    ///
    /// 规则：
    /// - 预览含任何 `issues`：抛第一条失败项的 `.validation(pointer:message:)`，不写库；
    /// - 没有可导入条目：抛 `.validation`（单源指针 `""`，批量包 `/sources`）；
    /// - 冲突（库中已存在同 id）：
    ///   - `replaceExisting == false`（用户取消/未确认）：抛 `.validation`，指针指向第一个冲突条目
    ///     （批量包 `/sources/<i>/id`，单源 `/id`），不写库；
    ///   - `replaceExisting == true`（用户确认替换）：覆盖同 id 行，保留库中原 `created_at`；
    /// - 每条记录由规范化文档组装（`makeBookSource(now:)`）：`enabled` 取文档值，测试结果字段清空
    ///   （替换后需重新测试），`created_at`/`updated_at` 取 `now`（替换时 `created_at` 保留原值）；
    /// - 同一事务内任何一条写入失败，整批回滚，不产生任何变更。
    @discardableResult
    public func importSources(
        from preview: SourceImportPreview,
        replaceExisting: Bool,
        now: Double
    ) throws -> SourceImportResult {
        do {
            if let firstIssue = preview.issues.first {
                throw AppError.validation(pointer: firstIssue.pointer, message: firstIssue.message)
            }
            guard !preview.sources.isEmpty else {
                throw AppError.validation(
                    pointer: preview.isBatch ? "/sources" : "",
                    message: "没有可导入的书源"
                )
            }
            let candidates = try preview.sources.map { normalized -> BookSource in
                try BookSourceColumnCheck.validated(normalized.makeBookSource(now: now))
            }
            let writer = self.writer
            return try writer.write { db -> SourceImportResult in
                let existing = Set(try String.fetchAll(db, sql: "SELECT id FROM book_source"))
                var inserted: [String] = []
                var replaced: [String] = []
                var firstConflictIndex: Int?
                var conflictIDs: [String] = []
                for (index, candidate) in candidates.enumerated() where existing.contains(candidate.id) {
                    if firstConflictIndex == nil {
                        firstConflictIndex = index
                    }
                    conflictIDs.append(candidate.id)
                    if replaceExisting {
                        replaced.append(candidate.id)
                    }
                }
                if let conflictIndex = firstConflictIndex, !replaceExisting {
                    let pointer = preview.isBatch ? "/sources/\(conflictIndex)/id" : "/id"
                    throw AppError.validation(
                        pointer: pointer,
                        message: "书源 id 已存在，需要确认替换：\(conflictIDs.joined(separator: "、"))"
                    )
                }
                var stored: [BookSource] = []
                stored.reserveCapacity(candidates.count)
                for candidate in candidates {
                    if !existing.contains(candidate.id) {
                        inserted.append(candidate.id)
                    }
                    stored.append(try Self.writeUpsert(candidate, in: db))
                }
                return SourceImportResult(
                    imported: stored,
                    insertedIDs: inserted.sorted(),
                    replacedIDs: replaced.sorted()
                )
            }
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.importSources", error)
        }
    }

    /// 导出单个书源为规范化后的单源对象（`enabled` 以列为准）；书源不存在时抛 `.notFound`。
    public func exportJSON(id: String) throws -> String {
        guard let source = try fetch(id: id) else {
            throw AppError.notFound(entity: "book_source", id: id)
        }
        do {
            return try SourceArchive.exportSingle(source)
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.exportJSON", error)
        }
    }

    /// 导出全部书源为批量包（`sources` 按 `id` 升序，`enabled` 以列为准）。
    public func exportAllJSON(exportedAt: String) throws -> String {
        let sources = try fetchAll()
        do {
            return try SourceArchive.exportAll(sources, exportedAt: exportedAt)
        } catch {
            throw AppError.wrapping(operation: "BookSourceRepository.exportAllJSON", error)
        }
    }

    // MARK: - 内部实现

    private static func exists(id: String, in db: Database) throws -> Bool {
        let count = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM book_source WHERE id = ?",
            arguments: [id]
        ) ?? 0
        return count > 0
    }

    /// 单条写入（须在事务内调用）：已存在则沿用库中的 `created_at`，整行保存。
    private static func writeUpsert(_ source: BookSource, in db: Database) throws -> BookSource {
        var stored = source
        if let existingCreatedAt = try Double.fetchOne(
            db,
            sql: "SELECT created_at FROM book_source WHERE id = ?",
            arguments: [source.id]
        ) {
            stored.createdAt = existingCreatedAt
        }
        try stored.save(db)
        return stored
    }
}

// MARK: - 列一致性校验（raw_json 为唯一事实来源）

/// `BookSource` 记录与 `raw_json` 的一致性核对（不做 Schema 级校验，后者由 M1 批次 3 的 `SourceValidator` 负责）。
private enum BookSourceColumnCheck {

    /// 表 `book_source` 中可由 `raw_json` 推导的字段与 JSON 列。
    private struct Probe: Decodable {
        let schemaVersion: Int?
        let id: String?
        let name: String?
        let charset: String?
        let queryCharset: String?
        let baseUrl: String?
        let searchUrl: String?
        let headers: JSONValue?
        let request: RequestProbe?
        let rules: JSONValue?
    }

    private struct RequestProbe: Decodable {
        let timeoutSeconds: Int?
        let retries: Int?
        let minIntervalMs: Int?
        let userAgent: String?
    }

    /// 仅用于等值比较的 JSON 值模型。`JSONDecoder` 对 Bool / 数字 / 字符串严格区分，不做隐式转换。
    private enum JSONValue: Decodable, Equatable {
        case object([String: JSONValue])
        case array([JSONValue])
        case string(String)
        case number(Double)
        case bool(Bool)
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([JSONValue].self) {
                self = .array(value)
            } else if let value = try? container.decode([String: JSONValue].self) {
                self = .object(value)
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值")
            }
        }
    }

    /// 校验通过时原样返回记录。
    static func validated(_ source: BookSource) throws -> BookSource {
        // 1) 三个派生 JSON 列必须是合法 JSON 对象。
        let headers = try object(source.headersJSON, pointer: "/headers", column: "headers_json")
        let request = try object(source.requestJSON, pointer: "/request", column: "request_json")
        let rules = try object(source.rulesJSON, pointer: "/rules", column: "rules_json")

        // 2) raw_json 必须是可解码的书源对象。
        guard let raw = try? JSONDecoder().decode(Probe.self, from: Data(source.rawJSON.utf8)) else {
            throw AppError.validation(pointer: "", message: "raw_json 不是合法的书源对象（JSON 语法或字段类型错误）")
        }

        // 3) 派生列与 raw_json 逐字段一致。
        let rawID = try required(raw.id, field: "id")
        try requireEqual(source.id, rawID, pointer: "/id", "id 与 raw_json 不一致")

        let rawName = try required(raw.name, field: "name")
        try requireEqual(source.name, rawName, pointer: "/name", "name 与 raw_json 不一致")

        let rawVersion = try required(raw.schemaVersion, field: "schemaVersion")
        try requireEqual(source.schemaVersion, rawVersion, pointer: "/schemaVersion", "schema_version 与 raw_json 不一致")

        let rawCharset = try required(raw.charset, field: "charset")
        try requireEqual(source.charset.rawValue, rawCharset, pointer: "/charset", "charset 与 raw_json 不一致")

        try requireEqual(
            source.queryCharset?.rawValue,
            raw.queryCharset,
            pointer: "/queryCharset",
            "query_charset 与 raw_json 不一致"
        )

        let rawBaseURL = try required(raw.baseUrl, field: "baseUrl")
        try requireEqual(source.baseURL, rawBaseURL, pointer: "/baseUrl", "base_url 与 raw_json 不一致")

        let rawSearchURL = try required(raw.searchUrl, field: "searchUrl")
        try requireEqual(source.searchURL, rawSearchURL, pointer: "/searchUrl", "search_url 与 raw_json 不一致")

        // 4) headers_json / rules_json 与 raw_json 对应对象语义相等。
        let rawHeaders = try required(raw.headers, field: "headers")
        try requireEqual(JSONValue.object(headers), rawHeaders, pointer: "/headers", "headers_json 与 raw_json.headers 不一致")

        let rawRules = try required(raw.rules, field: "rules")
        try requireEqual(JSONValue.object(rules), rawRules, pointer: "/rules", "rules_json 与 raw_json.rules 不一致")

        // 5) request_json 等于 raw_json.request 补齐缺省值后的对象。
        let normalizedRequest = normalizeRequest(raw.request)
        try requireEqual(
            JSONValue.object(request),
            JSONValue.object(normalizedRequest),
            pointer: "/request",
            "request_json 与补齐缺省值后的 raw_json.request 不一致"
        )

        return source
    }

    /// 与设计方案 3.7 一致的 `request` 缺省值，统一取自 `SourceRequestDefaults`
    /// （`SourceNormalizer` / `SourceRequest` 解码默认值用的是同一组常量，保证规范化结果不会被这里拒绝）。
    private static func normalizeRequest(_ request: RequestProbe?) -> [String: JSONValue] {
        var result: [String: JSONValue] = [
            "timeoutSeconds": .number(Double(request?.timeoutSeconds ?? SourceRequestDefaults.timeoutSeconds)),
            "retries": .number(Double(request?.retries ?? SourceRequestDefaults.retries)),
            "minIntervalMs": .number(Double(request?.minIntervalMs ?? SourceRequestDefaults.minIntervalMs)),
        ]
        if let userAgent = request?.userAgent {
            result["userAgent"] = .string(userAgent)
        }
        return result
    }

    private static func object(_ text: String, pointer: String, column: String) throws -> [String: JSONValue] {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        } catch {
            throw AppError.validation(pointer: pointer, message: "\(column) 不是合法的 JSON")
        }
        guard case let .object(dictionary) = value else {
            throw AppError.validation(pointer: pointer, message: "\(column) 必须是 JSON 对象")
        }
        return dictionary
    }

    private static func required<T>(_ value: T?, field: String) throws -> T {
        guard let value else {
            throw AppError.validation(pointer: "/\(field)", message: "raw_json 缺少 \(field)")
        }
        return value
    }

    private static func requireEqual<T: Equatable>(_ actual: T, _ expected: T, pointer: String, _ message: String) throws {
        if actual != expected {
            throw AppError.validation(pointer: pointer, message: message)
        }
    }
}
