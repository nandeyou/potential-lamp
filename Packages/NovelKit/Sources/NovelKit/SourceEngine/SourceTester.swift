import Foundation

/// 书源测试的单个阶段结果（设计方案 3.7）。
public struct SourceTestStep: Equatable, Sendable, Identifiable {

    public enum Stage: String, Sendable, CaseIterable {
        case search
        case detail
        case toc
        case content
    }

    public enum Status: String, Sendable {
        case passed
        case failed
        case skipped
    }

    public let stage: Stage
    public let status: Status
    /// 通过时的摘要（数量、字段、有效字符数、耗时）或失败/跳过原因。
    public let summary: String
    public let durationMs: Int
    /// 失败原因（`AppError` 文案）；通过/跳过时为 nil。
    public let errorText: String?
    /// 可操作建议（仅失败时给出）。
    public let suggestion: String?

    public var id: String { stage.rawValue }

    public init(stage: Stage, status: Status, summary: String, durationMs: Int, errorText: String? = nil, suggestion: String? = nil) {
        self.stage = stage
        self.status = status
        self.summary = summary
        self.durationMs = durationMs
        self.errorText = errorText
        self.suggestion = suggestion
    }
}

extension SourceTestStep.Stage {

    public var title: String {
        switch self {
        case .search:
            return "搜索"
        case .detail:
            return "详情"
        case .toc:
            return "目录"
        case .content:
            return "正文"
        }
    }
}

/// 书源测试报告：四阶段步骤 + 请求次数 + 总体结论。
public struct SourceTestReport: Equatable, Sendable {

    public let sourceID: String
    public let keyword: String
    public let steps: [SourceTestStep]
    /// 本次测试实际发出的 HTTP 尝试次数（含重试；上限 `SourceTester.defaultRequestLimit`）。
    public let requestCount: Int
    public let passed: Bool
    public let testedAt: Double
    public let durationMs: Int
    /// 写入书源 `last_error` 的摘要（"阶段：原因"，≤ 500 字符）；通过时为 nil。
    public let errorSummary: String?
    public let failedStage: SourceTestStep.Stage?

    public init(
        sourceID: String,
        keyword: String,
        steps: [SourceTestStep],
        requestCount: Int,
        passed: Bool,
        testedAt: Double,
        durationMs: Int,
        errorSummary: String?,
        failedStage: SourceTestStep.Stage?
    ) {
        self.sourceID = sourceID
        self.keyword = keyword
        self.steps = steps
        self.requestCount = requestCount
        self.passed = passed
        self.testedAt = testedAt
        self.durationMs = durationMs
        self.errorSummary = errorSummary
        self.failedStage = failedStage
    }
}

/// 书源测试器（设计方案 3.7 / SR-06）。
///
/// 链路：用示例关键词（默认“测试”）搜索 → 取第一条结果 → 详情 → 目录 → 第一章正文；最多 4 次请求（含重试，全部经同一限速器与预算）。
/// 输出四阶段报告（数量、字段、耗时、失败阶段、错误类型与可操作建议）。
/// `testAndRecord` 只更新书源的测试字段（`last_tested_at` / `last_test_ok` / `last_error`），不写 Book / Chapter / Cache，也不改 `enabled`。
public final class SourceTester: @unchecked Sendable {

    public static let defaultKeyword = "测试"
    /// 单次测试最多请求次数：搜索第一条 → 详情 → 目录 → 第一章正文（设计方案 3.7）。
    public static let defaultRequestLimit = 4

    private let engine: BookSourceEngine

    public init(engine: BookSourceEngine) {
        self.engine = engine
    }

    // MARK: - 测试

    /// 执行四阶段测试并返回报告（不写数据库）。
    public func test(
        source: BookSource,
        keyword: String = SourceTester.defaultKeyword,
        now: Double = Date().timeIntervalSince1970,
        requestLimit: Int = SourceTester.defaultRequestLimit
    ) async -> SourceTestReport {
        let budget = RequestBudget(limit: requestLimit)
        let started = ProcessInfo.processInfo.systemUptime
        var steps: [SourceTestStep] = []
        var failedStage: SourceTestStep.Stage?
        var errorSummary: String?

        // 1. 搜索
        var firstResult: SearchResultItem?
        let searchStarted = ProcessInfo.processInfo.systemUptime
        do {
            let results = try await engine.search(source: source, keyword: keyword, budget: budget)
            let ms = Self.milliseconds(since: searchStarted)
            if let first = results.first {
                let author = first.author.isEmpty ? "（无作者）" : first.author
                steps.append(SourceTestStep(
                    stage: .search,
                    status: .passed,
                    summary: "\(results.count) 条结果（示例：\(first.name) / \(author)），耗时 \(ms) ms",
                    durationMs: ms
                ))
                firstResult = first
            } else {
                let error = AppError.parsing("搜索返回 0 条结果（列表选择器未匹配到任何条目，或关键词无结果）")
                let step = Self.failedStep(stage: .search, error: error, durationMs: ms)
                steps.append(step)
                failedStage = .search
                errorSummary = "搜索：\(step.errorText ?? "")"
            }
        } catch {
            let ms = Self.milliseconds(since: searchStarted)
            let step = Self.failedStep(stage: .search, error: error, durationMs: ms)
            steps.append(step)
            failedStage = .search
            errorSummary = "搜索：\(step.errorText ?? "")"
        }

        // 2. 详情
        var detailInfo: BookDetailInfo?
        if let firstResult {
            let detailStarted = ProcessInfo.processInfo.systemUptime
            do {
                let info = try await engine.detail(source: source, bookURL: firstResult.detailURL, budget: budget)
                let ms = Self.milliseconds(since: detailStarted)
                let name = info.name.isEmpty ? "（空）" : info.name
                let author = info.author.isEmpty ? "（空）" : info.author
                let intro = info.intro.isEmpty ? "空" : "\(info.intro.count) 字"
                let cover = info.coverURL == nil ? "无" : "有"
                steps.append(SourceTestStep(
                    stage: .detail,
                    status: .passed,
                    summary: "书名：\(name)；作者：\(author)；简介：\(intro)；封面：\(cover)，耗时 \(ms) ms",
                    durationMs: ms
                ))
                detailInfo = info
            } catch {
                let ms = Self.milliseconds(since: detailStarted)
                let step = Self.failedStep(stage: .detail, error: error, durationMs: ms)
                steps.append(step)
                failedStage = .detail
                errorSummary = "详情：\(step.errorText ?? "")"
            }
        } else {
            steps.append(SourceTestStep(stage: .detail, status: .skipped, summary: "前一步（搜索）未得到结果，未执行", durationMs: 0))
        }

        // 3. 目录
        var firstEntry: TOCEntry?
        if let detailInfo {
            let tocStarted = ProcessInfo.processInfo.systemUptime
            do {
                let entries = try await engine.toc(source: source, detail: detailInfo, budget: budget)
                let ms = Self.milliseconds(since: tocStarted)
                steps.append(SourceTestStep(
                    stage: .toc,
                    status: .passed,
                    summary: "\(entries.count) 章（第一章：\(entries[0].name)），耗时 \(ms) ms",
                    durationMs: ms
                ))
                firstEntry = entries[0]
            } catch {
                let ms = Self.milliseconds(since: tocStarted)
                let step = Self.failedStep(stage: .toc, error: error, durationMs: ms)
                steps.append(step)
                failedStage = .toc
                errorSummary = "目录：\(step.errorText ?? "")"
            }
        } else {
            steps.append(SourceTestStep(stage: .toc, status: .skipped, summary: "前一步（详情）失败，未执行", durationMs: 0))
        }

        // 4. 正文（第一章）
        if let detailInfo, let firstEntry {
            let contentStarted = ProcessInfo.processInfo.systemUptime
            do {
                let content = try await engine.content(
                    source: source,
                    bookURL: detailInfo.finalURL,
                    chapterURL: firstEntry.url,
                    budget: budget
                )
                let ms = Self.milliseconds(since: contentStarted)
                steps.append(SourceTestStep(
                    stage: .content,
                    status: .passed,
                    summary: "有效字符 \(content.effectiveCharacterCount)，段落 \(content.paragraphs.count)，耗时 \(ms) ms",
                    durationMs: ms
                ))
            } catch {
                let ms = Self.milliseconds(since: contentStarted)
                let step = Self.failedStep(stage: .content, error: error, durationMs: ms)
                steps.append(step)
                failedStage = .content
                errorSummary = "正文：\(step.errorText ?? "")"
            }
        } else {
            steps.append(SourceTestStep(stage: .content, status: .skipped, summary: "前一步未通过，未执行", durationMs: 0))
        }

        let totalMs = Self.milliseconds(since: started)
        let passed = failedStage == nil
        return SourceTestReport(
            sourceID: source.id,
            keyword: keyword,
            steps: steps,
            requestCount: budget.count,
            passed: passed,
            testedAt: now,
            durationMs: totalMs,
            errorSummary: passed ? nil : errorSummary,
            failedStage: failedStage
        )
    }

    // MARK: - 测试并记录

    /// 执行测试并把结果写回书源的测试字段（`last_tested_at` / `last_test_ok` / `last_error`）。
    /// 不写 Book / Chapter / Cache，不改 `enabled` 与 `updated_at`。
    @discardableResult
    public func testAndRecord(
        source: BookSource,
        in repository: BookSourceRepository,
        keyword: String = SourceTester.defaultKeyword,
        now: Double = Date().timeIntervalSince1970
    ) async throws -> SourceTestReport {
        let report = await test(source: source, keyword: keyword, now: now)
        try repository.recordTestResult(
            id: source.id,
            passed: report.passed,
            testedAt: report.testedAt,
            errorSummary: report.errorSummary
        )
        return report
    }

    // MARK: - 文案与建议

    /// 把任意错误转成展示用文本。
    static func describe(_ error: Error) -> String {
        if let appError = error as? AppError {
            return appError.errorDescription ?? "未知错误"
        }
        if let exceeded = error as? RequestBudgetExceeded {
            return "已达到单次测试的请求上限（\(exceeded.limit) 次，含重试），已停止"
        }
        return error.localizedDescription
    }

    /// 按错误分类给出可操作建议。
    static func suggestion(for error: Error) -> String {
        guard let appError = error as? AppError else {
            if error is RequestBudgetExceeded {
                return "测试最多 \(SourceTester.defaultRequestLimit) 次请求（含重试）：检查 request.retries 是否过高或 content.url 是否用了提取器"
            }
            return "查看书源规则与站点当前页面结构"
        }
        switch appError {
        case let .network(failure):
            switch failure.kind {
            case .atsBlocked:
                return "当前构建仅支持 HTTPS：请把 baseUrl 与 searchUrl 改为 https:// 地址"
            case let .httpStatus(code):
                switch code {
                case 401, 403:
                    return "页面需要登录或拒绝访问，本应用不做绕过；请换公开可访问的书源或稍后再试"
                case 404, 410:
                    return "地址不存在（HTTP \(code)）：检查 baseUrl、searchUrl 与 URL 模板变量"
                case 429:
                    return "请求过于频繁（HTTP 429）：稍后再试，或调大 request.minIntervalMs"
                case 500...599:
                    return "站点服务器错误（HTTP \(code)）：稍后再试"
                default:
                    return "检查 URL 是否正确、站点是否可访问"
                }
            case .timeout:
                return "请求超时：检查网络，或适当调大 request.timeoutSeconds"
            case .offline:
                return "无法连接站点：检查设备网络与站点是否可访问"
            case .responseTooLarge:
                return "响应超过 5 MB：检查 URL 是否指向了列表页、大文件或错误地址"
            case .cancelled:
                return "请求被取消"
            case .other:
                return "网络请求失败：检查 URL 与网络"
            }
        case .decoding:
            return "编码不匹配：把 charset 改为 auto，或改成站点实际编码（gbk / gb18030 / utf-8）"
        case .parsing:
            return "解析失败：核对当前阶段的选择器 / 正则 / JSONPath 与页面结构（站点可能已改版）"
        case .emptyContent:
            return "正文过短或为空：核对 content.text 选择器是否正确、清理规则是否删多了，或页面是否依赖 JS 渲染"
        case .accessRestricted:
            return "页面提示需要登录 / 验证码 / 付费：本应用不做绕过，请换公开可读的书源或章节"
        case let .unsupportedEngine(engine):
            return "规则使用了 \(engine) 引擎，当前构建未启用（可保存并标记，但无法执行）"
        case .validation:
            return "书源校验失败：请重新编辑并校验规则"
        case .sourceMissing:
            return "书源已被删除：只能阅读已缓存章节；如需在线获取，请重新导入并启用对应书源"
        case .notFound, .storage:
            return "本地数据读写失败：请重试"
        }
    }

    // MARK: - 私有辅助

    private static func failedStep(stage: SourceTestStep.Stage, error: Error, durationMs: Int) -> SourceTestStep {
        let text = describe(error)
        return SourceTestStep(
            stage: stage,
            status: .failed,
            summary: "失败：\(text)",
            durationMs: durationMs,
            errorText: text,
            suggestion: suggestion(for: error)
        )
    }

    private static func milliseconds(since start: TimeInterval) -> Int {
        Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
    }
}
