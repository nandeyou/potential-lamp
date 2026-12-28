import Foundation
import SwiftSoup

/// HTML 文档封装（SwiftSoup，设计方案 3.3 / 3.4）。
///
/// - 解析失败 → `AppError.parsing`；
/// - CSS 选择器无效 → `AppError.parsing`（空匹配不算错误）；
/// - 纯文本提取使用块感知遍历（`HTMLText.blockAwareText`），不依赖 SwiftSoup 的 `text()` 空白策略。
public struct HTMLDocument {

    let document: Document

    init(document: Document) {
        self.document = document
    }

    public static func parse(_ html: String) throws -> HTMLDocument {
        do {
            return HTMLDocument(document: try SwiftSoup.parse(html))
        } catch {
            throw AppError.parsing("HTML 解析失败（内容可能不是合法 HTML）")
        }
    }

    /// 页面标题（`<title>`）；没有时返回空串。
    public func title() -> String {
        if let title = try? document.title(), !title.isEmpty {
            return title
        }
        return ""
    }

    /// 按 CSS 选择器查询，返回匹配元素（按文档顺序）。
    func select(_ selector: String) throws -> [Element] {
        do {
            return try document.select(selector).array()
        } catch {
            throw AppError.parsing("CSS 选择器无效或无法求值：\(selector)")
        }
    }

    /// 删除所有匹配元素（内置安全清理 / `clean` 的 css 步骤）；没有匹配不算错误。
    func remove(selector: String) throws {
        let elements = try select(selector)
        for element in elements {
            try element.remove()
        }
    }

    /// 删除文档中的全部 HTML 注释（内置安全清理的一部分，不可关闭）。
    func removeComments() {
        removeComments(in: document)
    }

    private func removeComments(in node: Node) {
        for child in node.getChildNodes() {
            if child is Comment {
                try? child.remove()
            } else {
                removeComments(in: child)
            }
        }
    }

    /// 序列化整个文档为 HTML（正则提取器/切片时使用）。
    func html() throws -> String {
        do {
            return try document.html()
        } catch {
            throw AppError.parsing("HTML 序列化失败")
        }
    }

    /// 块感知纯文本（保留 `<br>` 与块级边界为换行；跳过脚本/样式等不可见内容）。
    public func text() -> String {
        HTMLText.blockAwareText(of: document)
    }
}

/// 块感知文本提取（设计方案 3.3 `css` 字段语义 / 3.4 第 4 步）。
///
/// - 文本节点原样输出（空白压缩与分段交给 `ParagraphNormalizer`）；
/// - `<br>` → `\n`；
/// - 块级标签（`p` / `div` / `li` / `h1`–`h6` / `tr` / `blockquote` / `section` …）前后各插入一个换行边界（不重复插入）；
/// - 不可见且不属于正文的标签（`script` / `style` / `noscript` / `template` / `iframe` / `svg` / `canvas` / `form` / `button`）整体跳过；
/// - 注释、`DataNode` 等其它节点跳过。
public enum HTMLText {

    /// 文本提取时整体跳过的标签（与正文内置清理的集合保持一致）。
    static let skippedTags: Set<String> = [
        "script", "style", "noscript", "template", "iframe", "svg", "canvas", "form", "button"
    ]

    /// 视为块级边界的标签（边界转换为换行）。
    static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "dd", "div", "dl", "dt", "fieldset",
        "figcaption", "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr",
        "html", "li", "main", "nav", "ol", "p", "pre", "section", "table", "tbody", "tfoot",
        "thead", "tr", "ul"
    ]

    public static func blockAwareText(of node: Node) -> String {
        var output = ""
        appendBlockAware(node, into: &output)
        return output
    }

    static func blockAwareText(of element: Element) -> String {
        var output = ""
        appendBlockAware(element, into: &output)
        return output
    }

    private static func appendBlockAware(_ node: Node, into output: inout String) {
        if let textNode = node as? TextNode {
            output += textNode.getWholeText()
            return
        }
        guard let element = node as? Element else {
            // Comment / DataNode / XmlDeclaration 等：跳过
            return
        }
        let tag = element.tagName().lowercased()
        if skippedTags.contains(tag) {
            return
        }
        if tag == "br" {
            output += "\n"
            return
        }
        let isBlock = blockTags.contains(tag)
        if isBlock && !output.isEmpty && !output.hasSuffix("\n") {
            output += "\n"
        }
        for child in element.getChildNodes() {
            appendBlockAware(child, into: &output)
        }
        if isBlock && !output.isEmpty && !output.hasSuffix("\n") {
            output += "\n"
        }
    }
}
