import Foundation

// MARK: - 导入结果模型

/// 单条导入失败记录（一条失败项只报告该条目遇到的第一个错误）。
public struct SourceImportIssue: Equatable, Sendable {

    /// 批量包中 `sources` 的下标（从 0 开始）；单源导入或批量包顶层错误为 nil。
    public let index: Int?
    /// 该项声明的 `id`（能读到且为字符串时）；顶层错误为 nil。
    public let id: String?
    /// RFC 6901 JSON Pointer，相对**整个输入文档**：单源如 `/request/retries`；
    /// 批量包条目如 `/sources/1/request/retries`；批量包顶层如 `/format`、`/sources`。
    public let pointer: String
    public let message: String

    public init(index: Int?, id: String?, pointer: String, message: String) {
        self.index = index
        self.id = id
        self.pointer = pointer
        self.message = message
    }
}

/// 导入内容的来源格式。
public enum SourceImportOrigin: String, Equatable, Sendable {
    /// 本应用 v1 单源或批量包。
    case novelReader
    /// 「阅读（Legado）」书源备份，经 `LegadoSourceAdapter` 适配为 v1 子集后导入。
    case legado
}

/// Legado 适配时被跳过的条目（不阻塞其余可转换条目的导入）。
public struct SourceImportSkip: Equatable, Sendable {
    /// 在原始输入中的下标（从 0 开始；单个 Legado 对象为 0）。
    public let index: Int
    /// 原书源名称（能读到且非空时）。
    public let name: String?
    /// 跳过原因（面向用户的中文说明）。
    public let reason: String

    public init(index: Int, name: String?, reason: String) {
        self.index = index
        self.name = name
        self.reason = reason
    }
}

/// 导入预览（只读结果，不产生任何数据库变更）。
///
/// - `sources`：通过 L1 + L2 校验并完成规范化的条目（按输入顺序）。若同一批内有失败项，
///   这里仍保留通过的那些条目供界面展示，但 `isValid == false`，整批不可导入；
/// - `issues`：全部失败项（顶层结构错误 + 每个校验失败的条目各一条 + 批内重复 id）；
/// - `conflictingIDs`：与库中已有书源同 id 的条目（升序去重）。冲突不是校验错误：
///   `isValid` 仍为 true，由界面提示“替换 / 取消”；
/// - `duplicateIDs`：同一批内重复出现的 id（升序去重）。批内重复无法自动决定保留哪一条，作为校验错误处理；
/// - `origin == .legado` 时由 `LegadoSourceAdapter` 产出：`sources` 是成功适配并通过 v1 校验的条目，
///   `skipped` 是逐条跳过的原因（非阻塞），仅当没有任何可导入条目时 `issues` 才非空。
public struct SourceImportPreview: Equatable, Sendable {

    /// 输入是否为批量包（含 `format` 或 `sources` 顶层键，或 Legado 书源数组）。
    public let isBatch: Bool
    public let sources: [NormalizedSource]
    public let issues: [SourceImportIssue]
    public let conflictingIDs: [String]
    public let duplicateIDs: [String]
    /// 输入来源：v1 书源 / 批量包（`.novelReader`）或 Legado 备份适配（`.legado`）。
    public let origin: SourceImportOrigin
    /// Legado 适配时被跳过的条目（非阻塞；v1 输入恒为空）。
    public let skipped: [SourceImportSkip]

    public init(
        isBatch: Bool,
        sources: [NormalizedSource],
        issues: [SourceImportIssue],
        conflictingIDs: [String],
        duplicateIDs: [String],
        origin: SourceImportOrigin = .novelReader,
        skipped: [SourceImportSkip] = []
    ) {
        self.isBatch = isBatch
        self.sources = sources
        self.issues = issues
        self.conflictingIDs = conflictingIDs
        self.duplicateIDs = duplicateIDs
        self.origin = origin
        self.skipped = skipped
    }

    /// 是否来自 Legado 备份适配。
    public var adaptedFromLegado: Bool { origin == .legado }

    /// 是否整批可导入（没有校验失败项；存在冲突时还需要用户确认替换）。
    public var isValid: Bool { issues.isEmpty }
    /// 是否存在需要用户确认“替换”的已有书源。
    public var hasConflicts: Bool { !conflictingIDs.isEmpty }
    /// 通过校验的条目 id（按输入顺序）。
    public var ids: [String] { sources.map { $0.document.id } }
}

/// 一次导入落库的结果。
public struct SourceImportResult: Equatable, Sendable {

    /// 实际写入的记录（按输入顺序；替换项保留库中原 `created_at`）。
    public let imported: [BookSource]
    /// 本次新增的书源 id（升序）。
    public let insertedIDs: [String]
    /// 本次覆盖的已有书源 id（升序）。
    public let replacedIDs: [String]

    public init(imported: [BookSource], insertedIDs: [String], replacedIDs: [String]) {
        self.imported = imported
        self.insertedIDs = insertedIDs
        self.replacedIDs = replacedIDs
    }
}

// MARK: - 导入 / 导出（纯逻辑）

/// 书源的导入解析、预览与导出（设计方案 3.7）。
///
/// **导入格式**
/// - 单源：一个符合 Schema 的书源对象；
/// - 批量：`{"format":"novelreader.sources","version":1,"exportedAt":"2026-12-28T00:00:00Z","sources":[<单源>, ...]}`。
///   顶层含 `format` 或 `sources` 键时按批量包解析，否则按单源解析。
///
/// **导入语义**
/// - 批量包逐项校验，收集**所有**失败项（每项取第一个错误，指针相对整个输入文档）；
///   任一项失败则 `isValid == false`，整批不导入（写库由 `BookSourceRepository.importSources` 在单事务内完成）；
/// - 批内重复 id 视为校验错误（无法决定保留哪一条）；与库中已有 id 冲突不算错误，由调用方按“替换 / 取消”处理；
/// - 导入不修改库：本类型只做解析、校验、规范化与导出。
///
/// **导出**
/// - 单源导出规范化后的单源对象；全部导出为批量包，`sources` 按 `id` 升序；
/// - `enabled` 以数据库列为准（运行时开关），其余字段来自 `raw_json` 并重新规范化，保证键排序、不转义斜杠；
/// - 导出内容可能包含 `headers` 中的 Cookie/Token 等敏感信息，调用方在展示/分享前必须提示，且不得写入日志。
public enum SourceArchive {

    public static let batchFormat = "novelreader.sources"
    public static let batchVersion = 1

    private static let batchTopLevelKeys: Set<String> = ["format", "version", "exportedAt", "sources"]
    private static let requiredBatchKeys = ["format", "version", "exportedAt", "sources"]
    /// RFC 3339 时间戳（如 `2026-12-28T00:00:00Z`、`2026-12-28T00:00:00.123+08:00`）。
    private static let timestampPattern = #"\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})\z"#

    // MARK: - 导入预览

    /// 解析并校验输入（不访问数据库）。`existingIDs` 用于计算 `conflictingIDs`。
    public static func inspect(
        jsonText: String,
        existingIDs: Set<String> = [],
        policy: SourceValidationPolicy = .strictHTTPS
    ) -> SourceImportPreview {
        inspect(data: Data(jsonText.utf8), existingIDs: existingIDs, policy: policy)
    }

    /// 解析并校验输入（不访问数据库）。语法错误、结构错误与全部失败项都体现在返回的 `issues` 中，本方法不抛错。
    public static func inspect(
        data: Data,
        existingIDs: Set<String> = [],
        policy: SourceValidationPolicy = .strictHTTPS
    ) -> SourceImportPreview {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            return failure(isBatch: false, issue: SourceImportIssue(
                index: nil,
                id: nil,
                pointer: "",
                message: "JSON 语法错误：无法解析为合法 JSON"
            ))
        }
        // 阅读（Legado）书源备份：数组、单个 Legado 对象或 {"sources":[…]} 包装 → 先适配为 v1 子集
        if LegadoSourceAdapter.isLegadoInput(value) {
            return LegadoSourceAdapter.inspect(value: value, existingIDs: existingIDs, policy: policy)
        }
        guard let object = value.objectValue else {
            return failure(isBatch: false, issue: SourceImportIssue(
                index: nil,
                id: nil,
                pointer: "",
                message: "书源或批量包必须是 JSON 对象"
            ))
        }
        if object["format"] != nil || object["sources"] != nil {
            return inspectBatch(object, existingIDs: existingIDs, policy: policy)
        }
        return inspectSingle(value: value, existingIDs: existingIDs, policy: policy)
    }

    // MARK: - 单源

    private static func inspectSingle(
        value: JSONValue,
        existingIDs: Set<String>,
        policy: SourceValidationPolicy
    ) -> SourceImportPreview {
        let declaredID = value.objectValue?["id"]?.stringValue
        do {
            let document = try SourceValidator.validate(value: value, policy: policy)
            let normalized = try SourceNormalizer.normalize(document)
            let conflicts = existingIDs.contains(document.id) ? [document.id] : []
            return SourceImportPreview(
                isBatch: false,
                sources: [normalized],
                issues: [],
                conflictingIDs: conflicts,
                duplicateIDs: []
            )
        } catch {
            return failure(isBatch: false, issue: importIssue(from: error, prefix: "", index: nil, id: declaredID))
        }
    }

    // MARK: - 批量包

    private static func inspectBatch(
        _ object: [String: JSONValue],
        existingIDs: Set<String>,
        policy: SourceValidationPolicy
    ) -> SourceImportPreview {
        var issues: [SourceImportIssue] = []

        // 1) 顶层结构：未知字段、必填字段、字段类型与取值
        for key in object.keys.sorted() where !batchTopLevelKeys.contains(key) {
            issues.append(SourceImportIssue(index: nil, id: nil, pointer: subpointer("", key), message: "未知字段：\(key)"))
        }
        for key in requiredBatchKeys where object[key] == nil {
            issues.append(SourceImportIssue(index: nil, id: nil, pointer: subpointer("", key), message: "缺少必填字段：\(key)"))
        }

        if let formatValue = object["format"] {
            if let format = formatValue.stringValue {
                if format != batchFormat {
                    issues.append(SourceImportIssue(
                        index: nil, id: nil, pointer: "/format",
                        message: "format 必须为 \"\(batchFormat)\""
                    ))
                }
            } else {
                issues.append(SourceImportIssue(index: nil, id: nil, pointer: "/format", message: "format 必须是字符串"))
            }
        }
        if let versionValue = object["version"] {
            if let version = versionValue.intValue {
                if version != batchVersion {
                    issues.append(SourceImportIssue(
                        index: nil, id: nil, pointer: "/version",
                        message: "不支持的批量包版本：\(version)（当前仅支持 \(batchVersion)）"
                    ))
                }
            } else {
                issues.append(SourceImportIssue(index: nil, id: nil, pointer: "/version", message: "version 必须是整数"))
            }
        }
        if let exportedValue = object["exportedAt"] {
            if let text = exportedValue.stringValue {
                if !matches(text, pattern: timestampPattern) {
                    issues.append(SourceImportIssue(
                        index: nil, id: nil, pointer: "/exportedAt",
                        message: "exportedAt 必须是 ISO 8601 UTC 时间戳（如 2026-12-28T00:00:00Z）"
                    ))
                }
            } else {
                issues.append(SourceImportIssue(index: nil, id: nil, pointer: "/exportedAt", message: "exportedAt 必须是字符串"))
            }
        }

        // 顶层信封有错时不再逐项校验：整批格式都不可信，直接返回顶层失败项
        if !issues.isEmpty {
            return SourceImportPreview(isBatch: true, sources: [], issues: issues, conflictingIDs: [], duplicateIDs: [])
        }

        // 2) sources 数组
        guard let sourcesValue = object["sources"] else {
            return SourceImportPreview(isBatch: true, sources: [], issues: issues, conflictingIDs: [], duplicateIDs: [])
        }
        guard let items = sourcesValue.arrayValue else {
            issues.append(SourceImportIssue(index: nil, id: nil, pointer: "/sources", message: "sources 必须是数组"))
            return SourceImportPreview(isBatch: true, sources: [], issues: issues, conflictingIDs: [], duplicateIDs: [])
        }
        guard !items.isEmpty else {
            issues.append(SourceImportIssue(index: nil, id: nil, pointer: "/sources", message: "sources 不能为空"))
            return SourceImportPreview(isBatch: true, sources: [], issues: issues, conflictingIDs: [], duplicateIDs: [])
        }

        // 3) 逐项校验：收集全部失败项（每项第一个错误），通过的条目继续规范化
        var normalizedList: [NormalizedSource] = []
        var firstIndexByID: [String: Int] = [:]
        var duplicateSet = Set<String>()
        for (index, item) in items.enumerated() {
            let prefix = "/sources/\(index)"
            let declaredID = item.objectValue?["id"]?.stringValue
            do {
                let document = try SourceValidator.validate(value: item, policy: policy)
                let normalized = try SourceNormalizer.normalize(document)
                normalizedList.append(normalized)
                if let firstIndex = firstIndexByID[document.id] {
                    duplicateSet.insert(document.id)
                    issues.append(SourceImportIssue(
                        index: index,
                        id: document.id,
                        pointer: subpointer(prefix, "id"),
                        message: "书源 id \"\(document.id)\" 在本批中重复（首次出现于下标 \(firstIndex) 的条目）"
                    ))
                } else {
                    firstIndexByID[document.id] = index
                }
            } catch {
                issues.append(importIssue(from: error, prefix: prefix, index: index, id: declaredID))
            }
        }

        let validIDs = Set(normalizedList.map { $0.document.id })
        let conflicts = validIDs.intersection(existingIDs).sorted()
        let duplicates = duplicateSet.sorted()
        return SourceImportPreview(
            isBatch: true,
            sources: normalizedList,
            issues: issues,
            conflictingIDs: conflicts,
            duplicateIDs: duplicates
        )
    }

    // MARK: - 导出

    /// 把日期格式化为导出用的 ISO 8601 UTC 时间戳（如 `2026-12-28T00:00:00Z`）。
    public static func exportedAtString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    /// 导出单个书源为规范化后的单源对象（`enabled` 以数据库列为准）。
    public static func exportSingle(_ source: BookSource) throws -> String {
        try exportNormalized(source).rawJSON
    }

    /// 导出全部书源为批量包：`sources` 按 `id` 升序，`enabled` 以数据库列为准。
    ///
    /// - `exportedAt` 必须是 RFC 3339 时间戳（可用 `exportedAtString(from:)` 生成）；
    /// - `sources` 为空、含重复 id 或时间戳非法时抛 `.validation`。
    public static func exportAll(_ sources: [BookSource], exportedAt: String) throws -> String {
        guard !sources.isEmpty else {
            throw AppError.validation(pointer: "/sources", message: "没有可导出的书源")
        }
        guard matches(exportedAt, pattern: timestampPattern) else {
            throw AppError.validation(
                pointer: "/exportedAt",
                message: "exportedAt 必须是 ISO 8601 UTC 时间戳（如 2026-12-28T00:00:00Z）"
            )
        }
        var seen = Set<String>()
        var sorted: [BookSource] = []
        sorted.reserveCapacity(sources.count)
        for source in sources.sorted(by: { $0.id < $1.id }) {
            guard seen.insert(source.id).inserted else {
                throw AppError.validation(pointer: "/sources", message: "导出列表中存在重复 id：\(source.id)")
            }
            sorted.append(source)
        }
        let items = try sorted.map { try exportSingle($0) }
        let exportedAtJSON = try SourceNormalizer.canonicalJSONString(exportedAt)
        // 顶层键按字典序：exportedAt、format、sources、version
        return "{\"exportedAt\":\(exportedAtJSON),\"format\":\"\(batchFormat)\",\"sources\":[\(items.joined(separator: ","))],\"version\":\(batchVersion)}"
    }

    /// 把库中记录还原为规范化书源：`enabled` 取列值，其余字段取 `raw_json`。
    private static func exportNormalized(_ source: BookSource) throws -> NormalizedSource {
        let document: BookSourceDocument
        do {
            document = try JSONDecoder().decode(BookSourceDocument.self, from: Data(source.rawJSON.utf8))
        } catch {
            throw AppError.validation(pointer: "", message: "书源记录无法导出：raw_json 不是合法的书源文档")
        }
        guard document.id == source.id else {
            throw AppError.validation(pointer: "/id", message: "书源记录无法导出：id 与 raw_json 不一致")
        }
        var edited = document
        edited.enabled = source.enabled
        do {
            return try SourceNormalizer.normalize(edited)
        } catch {
            throw AppError.validation(pointer: "", message: "书源记录无法导出：规范化失败")
        }
    }

    // MARK: - 内部辅助

    private static func failure(isBatch: Bool, issue: SourceImportIssue) -> SourceImportPreview {
        SourceImportPreview(isBatch: isBatch, sources: [], issues: [issue], conflictingIDs: [], duplicateIDs: [])
    }

    /// 把校验/规范化抛出的错误转成失败项；`pointer` 补上条目前缀（单源前缀为空，批量包为 `/sources/<i>`）。
    private static func importIssue(from error: Error, prefix: String, index: Int?, id: String?) -> SourceImportIssue {
        if let appError = error as? AppError, case let .validation(pointer, message) = appError {
            return SourceImportIssue(index: index, id: id, pointer: prefix + pointer, message: message)
        }
        return SourceImportIssue(index: index, id: id, pointer: prefix, message: "书源文档无法解析")
    }

    private static func subpointer(_ base: String, _ token: String) -> String {
        let escaped = token
            .replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
        return base + "/" + escaped
    }

    private static func matches(_ text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
