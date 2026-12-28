import Foundation

/// `request` 的缺省值与取值范围（设计方案 3.7；docs/schema/book-source.schema.json 的 `$defs.request`）。
///
/// **唯一事实来源**，以下三处都引用这里的常量，避免导入时的规范化结果被入库前的一致性核对拒绝：
/// - 批次 2a `BookSourceColumnCheck`（入库前列一致性核对：`request_json` = `raw_json.request` 补齐缺省值）；
/// - 批次 3 `SourceValidator`（L1 范围校验）与 `SourceRequest` 的解码默认值；
/// - 批次 3 `SourceNormalizer`（补齐缺省值后输出 `request_json` 与 `raw_json.request`）。
public enum SourceRequestDefaults {

    /// `timeoutSeconds` 缺省值（秒）。
    public static let timeoutSeconds = 15
    /// `retries` 缺省值（次）。
    public static let retries = 1
    /// `minIntervalMs` 缺省值（毫秒）。
    public static let minIntervalMs = 1000

    /// `timeoutSeconds` 允许范围（Schema：minimum 5，maximum 60）。
    public static let timeoutSecondsRange = 5...60
    /// `retries` 允许范围（Schema：minimum 0，maximum 3）。
    public static let retriesRange = 0...3
    /// `minIntervalMs` 允许范围（Schema：minimum 0，maximum 10000）。
    public static let minIntervalMsRange = 0...10_000
}
