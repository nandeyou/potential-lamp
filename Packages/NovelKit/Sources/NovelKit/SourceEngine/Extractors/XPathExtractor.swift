import Foundation

/// XPath 引擎（可选扩展，设计方案 3.1 / 3.3）。
///
/// 编译开关 `ENABLE_XPATH_ENGINE` 默认关闭（v1 默认构建 `isEnabled == false`）：
/// - 导入与保存允许使用 `xpath` 的书源（校验通过并标记“需要 XPath”，见 `BookSourceDocument.usesXPath`）；
/// - 测试、搜索、详情、目录、正文执行到 `xpath` 提取器或 `clean` 规则时返回 `AppError.unsupportedEngine("xpath")`。
///
/// 将来启用时在 `Extractors` / `ContentCleaner` 的 `xpath` 分支接入系统 libxml2 实现，其余管线不变。
public enum XPathEngine {

    /// 当前构建是否启用 XPath 引擎。
    public static let isEnabled = false

    /// 未启用时统一返回的错误。
    public static var unsupportedError: AppError {
        AppError.unsupportedEngine("xpath")
    }
}
