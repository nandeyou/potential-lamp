import Foundation

/// 搜索结果条目（聚合搜索的单个结果）。
public struct SearchResultItem: Equatable, Sendable {

    public let name: String
    public let author: String
    /// 解析后的详情页绝对地址（相对 `baseUrl` 解析）。
    public let detailURL: URL
    /// 最新章节（可选）。
    public let latestChapter: String?
    /// 来源书源 id。
    public let sourceID: String

    public init(name: String, author: String, detailURL: URL, latestChapter: String?, sourceID: String) {
        self.name = name
        self.author = author
        self.detailURL = detailURL
        self.latestChapter = latestChapter
        self.sourceID = sourceID
    }
}

/// 详情页解析结果（`rules.detail`）。
public struct BookDetailInfo: Equatable, Sendable {

    public let name: String
    public let author: String
    public let intro: String
    /// 封面绝对地址；为空或不是 http/https 时为 nil（UI 显示占位图）。
    public let coverURL: URL?
    /// 目录页绝对地址（`tocUrl` 模板/提取器解析结果）。
    public let tocURL: URL
    /// 详情页跟随重定向后的最终 URL（`{{bookUrl}}` 与相对地址解析的基准）。
    public let finalURL: URL

    public init(name: String, author: String, intro: String, coverURL: URL?, tocURL: URL, finalURL: URL) {
        self.name = name
        self.author = author
        self.intro = intro
        self.coverURL = coverURL
        self.tocURL = tocURL
        self.finalURL = finalURL
    }
}

/// 目录条目（`rules.toc`）。
public struct TOCEntry: Equatable, Sendable {

    public let name: String
    /// 章节页绝对地址（相对目录页最终 URL 解析）。
    public let url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }
}

/// 单章正文（`rules.content` 清洗后的唯一文本来源）。
public struct ChapterContent: Equatable, Sendable {

    /// 规范化后的非空段落。
    public let paragraphs: [String]
    /// `paragraphs.joined(separator: "\n")`。
    public let content: String
    /// 有效非空白字符数（≥ 20 才会返回）。
    public let effectiveCharacterCount: Int
    /// 实际取到正文的页面最终 URL（`content.url` 提取器可能指向另一页）。
    public let pageURL: URL

    public init(paragraphs: [String], pageURL: URL) {
        self.paragraphs = paragraphs
        self.content = paragraphs.joined(separator: "\n")
        self.effectiveCharacterCount = ParagraphNormalizer.effectiveCharacterCount(self.content)
        self.pageURL = pageURL
    }
}

/// 书源引擎（设计方案 3.x / 5.2）：搜索、详情、目录、正文四个阶段。
///
/// 约定：
/// - 所有网络请求都经同一 `RequestScheduler`（单源 `minIntervalMs` 限速 + 全局并发 ≤ 3），每一次尝试（含重试）都受限速与 `budget` 约束；
/// - 响应解码：`CharsetDecoder`（书源 `charset` + 响应 `Content-Type`）；U+FFFD 比例 > 5% → `AppError.decoding`；
/// - 阶段解析方式：搜索按 `search.list` 的引擎决定（jsonpath → JSON，否则 HTML）；详情按 detail 规则中出现的引擎决定；目录按 `toc.list`；正文始终 HTML；
/// - 相对 URL 基准：`search.detailUrl` → `baseUrl`；`detail.coverUrl` / `detail.tocUrl` → 详情页最终 URL；`toc.url` → 目录页最终 URL；
///   `content.url` → 章节 URL（设计方案 3.2 表）；
/// - 列表为空：搜索 → 返回 `[]`（无结果）；目录 → `AppError.parsing`（不覆盖旧目录）；正文 → 清洗阶段报 `emptyContent` / `accessRestricted`；
/// - `xpath` 引擎未启用 → `AppError.unsupportedEngine("xpath")`；不做任何登录/验证码/付费绕过。
public final class BookSourceEngine: @unchecked Sendable {

    private let client: HTTPClient
    private let scheduler: RequestScheduler

    public init(client: HTTPClient = HTTPClient(), scheduler: RequestScheduler = RequestScheduler()) {
        self.client = client
        self.scheduler = scheduler
    }

    // MARK: - 搜索

    /// 搜索：`searchUrl` 渲染（`{{keyword}}` 按 `queryCharset` 编码）→ 列表提取 → 在列表项作用域上提取字段。
    /// 缺少书名或详情链接的条目会被跳过；没有任何有效结果返回空数组（不算错误）。
    public func search(source: BookSource, keyword: String, budget: RequestBudget? = nil) async throws -> [SearchResultItem] {
        let resolved = try ResolvedSource(source)
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let variables = ["keyword": URLTemplateRenderer.encodeKeyword(trimmedKeyword, charset: resolved.queryCharset)]
        let rendered = try URLTemplateRenderer.render(resolved.searchURLTemplate, variables: variables)
        let searchURL = try URLResolver.resolve(rendered, relativeTo: nil)

        let page = try await fetchPage(url: searchURL, source: resolved, budget: budget)
        let input = try pageInput(text: page.text, usesJSON: resolved.rules.search.list.engine == .jsonpath)
        let items = try Extractors.listItems(resolved.rules.search.list, from: input)
        guard !items.isEmpty else { return [] }

        let rules = resolved.rules.search
        let base = URL(string: resolved.baseURLString)
        var results: [SearchResultItem] = []
        results.reserveCapacity(items.count)
        for item in items {
            let name = try Extractors.fieldString(rules.name, in: item)
            guard !name.isEmpty else { continue }
            let author = try Extractors.fieldString(rules.author, in: item)
            guard let detailURL = try Extractors.urlValue(rules.detailUrl, in: item, variables: [:], base: base) else { continue }
            var latestChapter: String?
            if let latestField = rules.latestChapter {
                let text = try Extractors.fieldString(latestField, in: item)
                latestChapter = text.isEmpty ? nil : text
            }
            results.append(SearchResultItem(
                name: name,
                author: author,
                detailURL: detailURL,
                latestChapter: latestChapter,
                sourceID: resolved.id
            ))
        }
        return results
    }

    // MARK: - 详情

    /// 详情：取 `bookURL` 页面 → 解析书名/作者/简介/封面/目录地址。
    /// 所有字段都为空时抛 `AppError.parsing`（页面结构变化或需要 JS 渲染）。
    public func detail(source: BookSource, bookURL: URL, budget: RequestBudget? = nil) async throws -> BookDetailInfo {
        let resolved = try ResolvedSource(source)
        let target = try URLResolver.resolve(bookURL.absoluteString, relativeTo: nil)
        let page = try await fetchPage(url: target, source: resolved, budget: budget)
        let rules = resolved.rules.detail
        let input = try pageInput(text: page.text, usesJSON: Self.detailUsesJSON(rules))

        let name = try Extractors.fieldString(rules.name, in: input)
        let author = try Extractors.fieldString(rules.author, in: input)
        let intro = try Extractors.fieldString(rules.intro, in: input)
        let coverURL = try Extractors.urlValue(rules.coverUrl, in: input, variables: [:], base: page.finalURL)
        let bookVariables = ["bookUrl": page.finalURL.absoluteString]
        let tocURL = try Extractors.urlValue(rules.tocUrl, in: input, variables: bookVariables, base: page.finalURL)

        if name.isEmpty && author.isEmpty && intro.isEmpty && coverURL == nil {
            throw AppError.parsing("详情页未解析到书名/作者/简介/封面（页面结构可能已变化，或页面依赖 JS 渲染）")
        }
        guard let tocURL else {
            throw AppError.parsing("详情页未能解析到目录地址（rules.detail.tocUrl 结果为空）")
        }
        return BookDetailInfo(
            name: name,
            author: author,
            intro: intro,
            coverURL: coverURL,
            tocURL: tocURL,
            finalURL: page.finalURL
        )
    }

    // MARK: - 目录

    /// 目录：取 `detail.tocURL` 页面 → 列表提取 → 章节名与章节地址。
    /// `{{bookUrl}}` 为详情页最终 URL，相对地址以目录页最终 URL 为基准；章节名为空或链接为空的条目跳过；
    /// 列表为空或全部无效 → `AppError.parsing`（调用方不得覆盖已有目录）。
    public func toc(source: BookSource, detail: BookDetailInfo, budget: RequestBudget? = nil) async throws -> [TOCEntry] {
        let resolved = try ResolvedSource(source)
        let target = try URLResolver.resolve(detail.tocURL.absoluteString, relativeTo: nil)
        let page = try await fetchPage(url: target, source: resolved, budget: budget)
        let rules = resolved.rules.toc
        let input = try pageInput(text: page.text, usesJSON: rules.list.engine == .jsonpath)
        let items = try Extractors.listItems(rules.list, from: input)
        guard !items.isEmpty else {
            throw AppError.parsing("目录为空或未匹配到章节列表（不会覆盖已有目录）")
        }

        let variables = ["bookUrl": detail.finalURL.absoluteString]
        var entries: [TOCEntry] = []
        entries.reserveCapacity(items.count)
        for item in items {
            let name = try Extractors.fieldString(rules.name, in: item)
            guard !name.isEmpty else { continue }
            guard let url = try Extractors.urlValue(rules.url, in: item, variables: variables, base: page.finalURL) else { continue }
            entries.append(TOCEntry(name: name, url: url))
        }
        guard !entries.isEmpty else {
            throw AppError.parsing("目录匹配到 \(items.count) 项，但章节名或章节链接全部为空")
        }
        return entries
    }

    // MARK: - 正文

    /// 正文：取章节页（或 `content.url` 指向的页面）→ 清洗 → 分段 → 校验。
    ///
    /// - `content.url` 省略或为模板：渲染（允许 `{{bookUrl}}`、`{{chapterUrl}}`）并相对章节 URL 解析，只请求目标页；
    /// - `content.url` 为提取器/管道：先取章节页，在页面上提取正文页地址（如规范页/AMP 页）再请求该地址；
    ///   提取为空或与章节页相同则直接复用已取到的页面（不重复请求）。
    ///
    /// - Throws: `AppError.network` / `.decoding` / `.parsing` / `.unsupportedEngine` / `.accessRestricted` / `.emptyContent`。
    public func content(source: BookSource, bookURL: URL, chapterURL: URL, budget: RequestBudget? = nil) async throws -> ChapterContent {
        let resolved = try ResolvedSource(source)
        let book = try URLResolver.resolve(bookURL.absoluteString, relativeTo: nil)
        let chapter = try URLResolver.resolve(chapterURL.absoluteString, relativeTo: nil)
        let variables = [
            "bookUrl": book.absoluteString,
            "chapterUrl": chapter.absoluteString
        ]
        let rules = resolved.rules.content

        // 已抓取的第一页（content.url 为提取器时先取章节页）
        var prefetched: (html: String, finalURL: URL)?
        var targetURL = chapter
        if let contentRule = rules.url {
            switch contentRule {
            case let .template(template):
                let rendered = try URLTemplateRenderer.render(template, variables: variables)
                targetURL = try URLResolver.resolve(rendered, relativeTo: chapter)
            case .extractor, .pipe:
                let first = try await fetchPage(url: chapter, source: resolved, budget: budget)
                let document = try HTMLDocument.parse(first.text)
                let extracted = try Extractors.fieldString(.pipe(contentRule.extractors), in: .document(document))
                if extracted.isEmpty {
                    prefetched = (first.text, first.finalURL)
                } else {
                    let extractedURL = try URLResolver.resolve(extracted, relativeTo: first.finalURL)
                    if Self.samePage(extractedURL, first.finalURL) || Self.samePage(extractedURL, chapter) {
                        prefetched = (first.text, first.finalURL)
                    } else {
                        targetURL = extractedURL
                    }
                }
            }
        }

        let html: String
        let pageURL: URL
        if let prefetched {
            html = prefetched.html
            pageURL = prefetched.finalURL
        } else {
            let page = try await fetchPage(url: targetURL, source: resolved, budget: budget)
            html = page.text
            pageURL = page.finalURL
        }

        let cleaned = try ContentCleaner.clean(html: html, rules: rules)
        return ChapterContent(paragraphs: cleaned.paragraphs, pageURL: pageURL)
    }

    // MARK: - 内部：抓取与解码

    private struct FetchedPage {
        let text: String
        let finalURL: URL
        let contentType: String?
    }

    /// 抓取一页并解码。每次 HTTP 尝试都经过 `scheduler.withSlot`（单源限速 + 全局并发 ≤ 3）并消耗 `budget`。
    private func fetchPage(url: URL, source: ResolvedSource, budget: RequestBudget?) async throws -> FetchedPage {
        let scheduler = self.scheduler
        let sourceID = source.id
        let minIntervalMs = source.request.minIntervalMs
        let gate = HTTPAttemptGate { _, operation in
            try await scheduler.withSlot(sourceID: sourceID, minIntervalMs: minIntervalMs) {
                try budget?.consume()
                return try await operation()
            }
        }
        let response = try await client.fetch(url: url, headers: source.headers, request: source.request, gate: gate)
        let decoded = CharsetDecoder.decode(
            response.data,
            charset: source.charset,
            contentTypeHeader: response.contentType
        )
        if decoded.replacementRatio > CharsetDecoder.suspiciousReplacementRatio {
            let percent = Int((decoded.replacementRatio * 100).rounded())
            throw AppError.decoding(
                "按 \(decoded.encodingLabel) 解码后出现 \(percent)% 的替换字符，请检查书源 charset 配置（可改为 auto 或站点实际编码）"
            )
        }
        return FetchedPage(text: decoded.text, finalURL: response.finalURL, contentType: response.contentType)
    }

    /// 按阶段需要把页面文本转成提取作用域：JSONPath 阶段解析为 JSON，其余解析为 HTML。
    private func pageInput(text: String, usesJSON: Bool) throws -> ExtractionInput {
        if usesJSON {
            return .json(try JSONPath.parseJSONValue(from: Data(text.utf8)))
        }
        return .document(try HTMLDocument.parse(text))
    }

    /// 详情阶段是否按 JSON 解析：任一 detail 字段的首个提取器是 jsonpath。
    static func detailUsesJSON(_ rules: DetailRules) -> Bool {
        let fields: [Field] = [rules.name, rules.author, rules.intro]
        if fields.contains(where: { $0.extractors.first?.engine == .jsonpath }) {
            return true
        }
        if rules.coverUrl.extractors.first?.engine == .jsonpath {
            return true
        }
        if rules.tocUrl.extractors.first?.engine == .jsonpath {
            return true
        }
        return false
    }

    private static func samePage(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.absoluteString == rhs.absoluteString
    }
}
