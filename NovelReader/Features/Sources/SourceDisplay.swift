import Foundation
import NovelKit

/// 书源相关的展示辅助（纯函数，供列表 / 预览 / 编辑器共用）。
enum SourceDisplay {

    /// 把任意错误转成可读文案（`AppError` 的文案带 JSON Pointer）。
    static func errorText(_ error: Error) -> String {
        if let appError = error as? AppError {
            return appError.errorDescription ?? String(describing: appError)
        }
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }

    /// `baseUrl` 的域名部分；解析失败时原样返回。
    static func host(of baseURL: String) -> String {
        if let host = URL(string: baseURL)?.host, !host.isEmpty {
            return host
        }
        return baseURL
    }

    static func charsetText(_ charset: SourceCharset) -> String {
        switch charset {
        case .auto:
            return "自动"
        case .utf8:
            return "UTF-8"
        case .gbk:
            return "GBK"
        case .gb18030:
            return "GB18030"
        }
    }

    static func keywordCharsetText(_ charset: KeywordCharset) -> String {
        switch charset {
        case .utf8:
            return "UTF-8"
        case .gbk:
            return "GBK"
        case .gb18030:
            return "GB18030"
        }
    }

    /// 从 `BookSource.rawJSON` 解码文档（列表页展示引擎类型用）；失败返回 nil。
    static func document(from source: BookSource) -> BookSourceDocument? {
        guard let data = source.rawJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BookSourceDocument.self, from: data)
    }

    /// 规则里用到的引擎（去重，固定顺序：CSS、正则、JSONPath、XPath）。
    static func engines(of document: BookSourceDocument) -> [String] {
        var found = Set<String>()

        func add(_ engine: ExtractorEngine) {
            switch engine {
            case .css: found.insert("CSS")
            case .regex: found.insert("正则")
            case .jsonpath: found.insert("JSONPath")
            case .xpath: found.insert("XPath")
            }
        }
        func add(_ engine: CleanEngine) {
            switch engine {
            case .css: found.insert("CSS")
            case .regex: found.insert("正则")
            case .xpath: found.insert("XPath")
            }
        }

        let search = document.rules.search
        add(search.list.engine)
        for extractor in search.name.extractors { add(extractor.engine) }
        for extractor in search.author.extractors { add(extractor.engine) }
        for extractor in search.detailUrl.extractors { add(extractor.engine) }
        for extractor in search.latestChapter?.extractors ?? [] { add(extractor.engine) }

        let detail = document.rules.detail
        for extractor in detail.name.extractors { add(extractor.engine) }
        for extractor in detail.author.extractors { add(extractor.engine) }
        for extractor in detail.intro.extractors { add(extractor.engine) }
        for extractor in detail.coverUrl.extractors { add(extractor.engine) }
        for extractor in detail.tocUrl.extractors { add(extractor.engine) }

        let toc = document.rules.toc
        add(toc.list.engine)
        for extractor in toc.name.extractors { add(extractor.engine) }
        for extractor in toc.url.extractors { add(extractor.engine) }

        let content = document.rules.content
        for extractor in content.url?.extractors ?? [] { add(extractor.engine) }
        for extractor in content.text.extractors { add(extractor.engine) }
        for rule in content.clean { add(rule.engine) }

        return ["CSS", "正则", "JSONPath", "XPath"].filter { found.contains($0) }
    }

    /// 把紧凑 JSON 文本排版成便于阅读的缩进格式（键排序、不转义斜杠）；解析失败时原样返回。
    static func prettyJSON(_ text: String) -> String {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let pretty = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let string = String(data: pretty, encoding: .utf8) else {
            return text
        }
        return string
    }

    /// 新建书源的起始模板（可通过校验的最小结构；`https://example.com` 不提供任何真实数据，请替换为自有规则）。
    static let newSourceTemplate = """
    {
      "schemaVersion": 1,
      "id": "example.source",
      "name": "新书源（请改成真实规则）",
      "enabled": true,
      "charset": "utf-8",
      "baseUrl": "https://example.com",
      "searchUrl": "https://example.com/search?q={{keyword}}",
      "headers": {
        "Accept": "text/html,application/xhtml+xml"
      },
      "rules": {
        "search": {
          "list": "css:.result-item",
          "name": "css:.title",
          "author": "css:.author",
          "detailUrl": "css:a@href"
        },
        "detail": {
          "name": "css:h1",
          "author": "css:.author",
          "intro": "css:.intro",
          "coverUrl": "css:img.cover@src",
          "tocUrl": "css:a.toc@href"
        },
        "toc": {
          "list": "css:.chapter-item",
          "name": "css:a",
          "url": "css:a@href"
        },
        "content": {
          "clean": ["css:script", "css:style"],
          "text": "css:#content p"
        }
      }
    }
    """
}
