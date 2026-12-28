import XCTest
@testable import NovelKit

/// 异步断言：期望抛出 `AppError.network` 并检查失败分类。
func expectNetworkFailure<T>(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> T,
    _ check: (NetworkFailure) -> Void
) async {
    do {
        _ = try await operation()
        XCTFail("应当抛出 AppError.network，但没有抛错", file: file, line: line)
    } catch let error as AppError {
        guard case let .network(failure) = error else {
            return XCTFail("应为 network，实际 \(error)", file: file, line: line)
        }
        check(failure)
    } catch {
        XCTFail("抛出的不是 AppError：\(error)", file: file, line: line)
    }
}

/// 异步断言：期望抛出 `AppError`（任意分类）。
func expectAppError<T>(
    file: StaticString = #filePath,
    line: UInt = #line,
    _ operation: () async throws -> T,
    _ check: (AppError) -> Void
) async {
    do {
        _ = try await operation()
        XCTFail("应当抛出 AppError，但没有抛错", file: file, line: line)
    } catch let error as AppError {
        check(error)
    } catch {
        XCTFail("抛出的不是 AppError：\(error)", file: file, line: line)
    }
}

/// `HTTPClient` 验收（设计方案 3.7 / M2 验收：超时与 5xx 重试、404/403 不重试、ATS 拦截、响应上限、取消、重定向）。
/// 全部使用 `URLProtocol` 桩，不访问真实网络。
final class HTTPClientTests: XCTestCase {

    private var client: HTTPClient!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        client = HTTPClient(
            configuration: HTTPClient.Configuration(retryBaseDelay: 0.005),
            session: StubURLProtocol.makeSession()
        )
    }

    override func tearDown() {
        StubURLProtocol.reset()
        client = nil
        super.tearDown()
    }

    private func request(retries: Int, timeout: Int = 10, userAgent: String? = nil) -> SourceRequest {
        SourceRequest(timeoutSeconds: timeout, retries: retries, minIntervalMs: 0, userAgent: userAgent)
    }

    // MARK: - 成功路径与请求头

    func testFetchSuccessReturnsDataFinalURLAndContentType() async throws {
        let url = URL(string: "https://books.example.com/api/search?q=%E6%B5%8B%E8%AF%95")!
        StubURLProtocol.registry.stub(url: url.absoluteString, .json(#"{"ok":true}"#))

        let response = try await client.fetch(
            url: url,
            headers: ["Accept": "application/json", "User-Agent": "HeaderUA/2.0"],
            request: request(retries: 0, timeout: 10, userAgent: "SourceUA/1.0")
        )

        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), #"{"ok":true}"#)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.finalURL, url)
        XCTAssertEqual(response.contentType, "application/json; charset=utf-8")

        let recorded = StubURLProtocol.registry.requests()
        XCTAssertEqual(recorded.count, 1)
        // headers.User-Agent 优先于 request.userAgent
        XCTAssertEqual(recorded[0].value(forHTTPHeaderField: "User-Agent"), "HeaderUA/2.0")
        XCTAssertEqual(recorded[0].value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(recorded[0].timeoutInterval, 10)
        XCTAssertEqual(recorded[0].httpMethod, "GET")
    }

    func testMakeRequestDropsForbiddenHeadersAndPrefersHeaderUserAgent() {
        let url = URL(string: "https://books.example.com/a")!
        let sourceRequest = SourceRequest(timeoutSeconds: 999, retries: 1, minIntervalMs: 0, userAgent: "SourceUA/1.0")
        let built = HTTPClient.makeRequest(
            url: url,
            headers: [
                "Host": "evil.example.org",
                "Content-Length": "999",
                "Connection": "keep-alive",
                "Transfer-Encoding": "chunked",
                "Proxy-Connection": "keep-alive",
                "X-Token": "abc",
                "user-agent": "HeaderUA/2.0"
            ],
            request: sourceRequest
        )

        XCTAssertEqual(built.httpMethod, "GET")
        XCTAssertEqual(built.value(forHTTPHeaderField: "User-Agent"), "HeaderUA/2.0")
        XCTAssertEqual(built.value(forHTTPHeaderField: "X-Token"), "abc")
        XCTAssertNil(built.value(forHTTPHeaderField: "Content-Length"))
        XCTAssertNil(built.value(forHTTPHeaderField: "Connection"))
        XCTAssertNil(built.value(forHTTPHeaderField: "Transfer-Encoding"))
        XCTAssertNil(built.value(forHTTPHeaderField: "Proxy-Connection"))
        XCTAssertNotEqual(built.value(forHTTPHeaderField: "Host"), "evil.example.org")
        // timeoutSeconds 超出 5...60 范围时夹到边界
        XCTAssertEqual(built.timeoutInterval, 60)

        // headers 没有 User-Agent 时用 request.userAgent
        let fromRequest = HTTPClient.makeRequest(url: url, headers: ["Accept": "*/*"], request: sourceRequest)
        XCTAssertEqual(fromRequest.value(forHTTPHeaderField: "User-Agent"), "SourceUA/1.0")

        // 两者都没有：不显式设置，交给系统默认；timeoutSeconds 过小夹到 5
        let bare = HTTPClient.makeRequest(
            url: url,
            headers: [:],
            request: SourceRequest(timeoutSeconds: 1, retries: 0, minIntervalMs: 0, userAgent: nil)
        )
        XCTAssertNil(bare.value(forHTTPHeaderField: "User-Agent"))
        XCTAssertEqual(bare.timeoutInterval, 5)
    }

    // MARK: - 重试策略

    func testTimeoutIsRetriedThenFailsAfterConfiguredRetries() async {
        let url = URL(string: "https://books.example.com/timeout")!
        StubURLProtocol.registry.stub(url: url.absoluteString, .failure(URLError(.timedOut)))

        await expectNetworkFailure({
            try await self.client.fetch(url: url, headers: [:], request: self.request(retries: 2))
        }) { failure in
            XCTAssertEqual(failure.kind, .timeout)
            XCTAssertEqual(failure.url, url.absoluteString)
        }
        // 1 次原始尝试 + 2 次重试
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 3)
    }

    func testTimeoutWithoutRetriesFailsImmediately() async {
        let url = URL(string: "https://books.example.com/timeout-once")!
        StubURLProtocol.registry.stub(url: url.absoluteString, .failure(URLError(.timedOut)))

        await expectNetworkFailure({
            try await self.client.fetch(url: url, headers: [:], request: self.request(retries: 0))
        }) { failure in
            XCTAssertEqual(failure.kind, .timeout)
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
    }

    func test5xxIsRetriedAndCanRecover() async throws {
        let url = URL(string: "https://books.example.com/flaky")!
        StubURLProtocol.registry.stubSequence(url: url.absoluteString, [
            .html("err", status: 500),
            .html("err", status: 503),
            .json(#"{"ok":1}"#)
        ])

        let response = try await client.fetch(url: url, headers: [:], request: request(retries: 2))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), #"{"ok":1}"#)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 3)
    }

    func test5xxExhaustsRetriesAndReportsLastStatus() async {
        let url = URL(string: "https://books.example.com/down")!
        StubURLProtocol.registry.stubSequence(url: url.absoluteString, [
            .html("err", status: 500),
            .html("err", status: 502),
            .html("err", status: 503)
        ])

        await expectNetworkFailure({
            try await self.client.fetch(url: url, headers: [:], request: self.request(retries: 1))
        }) { failure in
            // 第 1 次 500 → 重试 1 次 502 → 用尽重试，报最后一次状态
            XCTAssertEqual(failure.kind, .httpStatus(502))
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 2)
    }

    func testNonRetryableHTTPStatusesFailWithoutRetry() async {
        let cases: [(Int, String)] = [
            (400, "请求失败（HTTP 400）。"),
            (401, "访问受限（HTTP 401）：需要登录或无权访问，本应用不做任何绕过。"),
            (403, "访问受限（HTTP 403）：需要登录或无权访问，本应用不做任何绕过。"),
            (404, "页面不存在（HTTP 404）。"),
            (429, "请求过于频繁（HTTP 429），请稍后重试。")
        ]
        for (code, expectedText) in cases {
            StubURLProtocol.reset()
            let url = URL(string: "https://books.example.com/status/\(code)")!
            StubURLProtocol.registry.stub(url: url.absoluteString, .html("error page", status: code))

            await expectNetworkFailure({
                try await self.client.fetch(url: url, headers: [:], request: self.request(retries: 3))
            }) { failure in
                XCTAssertEqual(failure.kind, .httpStatus(code))
                // 错误文案面向用户给出明确原因（不绕过）
                let error = AppError.network(failure)
                XCTAssertEqual(error.errorDescription, expectedText)
            }
            // 即使配置了 3 次重试也不重试
            XCTAssertEqual(StubURLProtocol.registry.requests().count, 1, "HTTP \(code) 不应重试")
        }
    }

    func testOfflineAndATSSystemErrorsAreClassifiedAndNotRetried() async {
        let offlineURL = URL(string: "https://books.example.com/offline")!
        StubURLProtocol.registry.stub(url: offlineURL.absoluteString, .failure(URLError(.notConnectedToInternet)))
        await expectNetworkFailure({
            try await self.client.fetch(url: offlineURL, headers: [:], request: self.request(retries: 2))
        }) { failure in
            XCTAssertEqual(failure.kind, .offline)
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)

        let dnsURL = URL(string: "https://books.example.com/dns")!
        StubURLProtocol.registry.stub(url: dnsURL.absoluteString, .failure(URLError(.cannotFindHost)))
        await expectNetworkFailure({
            try await self.client.fetch(url: dnsURL, headers: [:], request: self.request(retries: 2))
        }) { failure in
            XCTAssertEqual(failure.kind, .offline)
        }

        // 系统 ATS 拦截（NSURLErrorAppTransportSecurityRequiresSecureConnection）同样归为 .atsBlocked
        let atsURL = URL(string: "https://books.example.com/ats")!
        StubURLProtocol.registry.stub(url: atsURL.absoluteString, .failure(URLError(.appTransportSecurityRequiresSecureConnection)))
        await expectNetworkFailure({
            try await self.client.fetch(url: atsURL, headers: [:], request: self.request(retries: 2))
        }) { failure in
            XCTAssertEqual(failure.kind, .atsBlocked)
        }
        let atsRequests = StubURLProtocol.registry.requests().filter { $0.url == atsURL }
        XCTAssertEqual(atsRequests.count, 1)
    }

    // MARK: - 严格 HTTPS 闸门

    func testPlainHTTPIsBlockedAsATSWithoutAnyRequestInDefaultBuild() async {
        let httpURL = URL(string: "http://books.example.com/plain")!
        StubURLProtocol.registry.stub(url: httpURL.absoluteString, .html("should never be fetched"))

        await expectNetworkFailure({
            try await self.client.fetch(url: httpURL, headers: [:], request: self.request(retries: 3))
        }) { failure in
            XCTAssertEqual(failure.kind, .atsBlocked)
            XCTAssertTrue(failure.message.contains("仅支持 HTTPS"), failure.message)
            // 面向用户的文案也明确提示仅支持 HTTPS
            let error = AppError.network(failure)
            XCTAssertEqual(error.errorDescription, "当前构建仅支持 HTTPS，系统已拦截不安全的 HTTP 请求。")
        }
        // 在发出任何请求之前就被拦截
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
    }

    func testInsecureHTTPAllowedOnlyWhenConfigured() async throws {
        let httpURL = URL(string: "http://books.example.com/plain")!
        StubURLProtocol.registry.stub(url: httpURL.absoluteString, .html("plain ok"))

        let insecureClient = HTTPClient(
            configuration: HTTPClient.Configuration(allowsInsecureHTTP: true, retryBaseDelay: 0.005),
            session: StubURLProtocol.makeSession()
        )
        let response = try await insecureClient.fetch(url: httpURL, headers: [:], request: request(retries: 0))
        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), "plain ok")
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
    }

    func testNonHTTPSchemesAreRejectedAsParsingWithoutRequest() async {
        for raw in ["file:///etc/passwd", "ftp://books.example.com/a", "data:text/html,hi"] {
            let url = URL(string: raw)!
            await expectAppError({
                try await self.client.fetch(url: url, headers: [:], request: self.request(retries: 0))
            }) { error in
                guard case let .parsing(message) = error else {
                    return XCTFail("\(raw) 应为 parsing，实际 \(error)")
                }
                XCTAssertTrue(message.contains("http/https"), message)
            }
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
    }

    // MARK: - 响应大小上限

    func testResponseSizeLimitByBodyAndByContentLength() async throws {
        let limited = HTTPClient(
            configuration: HTTPClient.Configuration(maximumResponseBytes: 100, retryBaseDelay: 0.005),
            session: StubURLProtocol.makeSession()
        )

        // 1) 实际字节数超限
        let bigURL = URL(string: "https://books.example.com/big")!
        StubURLProtocol.registry.stub(url: bigURL.absoluteString, .html(String(repeating: "a", count: 101)))
        await expectNetworkFailure({
            try await limited.fetch(url: bigURL, headers: [:], request: self.request(retries: 1))
        }) { failure in
            XCTAssertEqual(failure.kind, .responseTooLarge(100))
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)

        // 2) 声明的 Content-Length 超限
        let declaredURL = URL(string: "https://books.example.com/declared")!
        StubURLProtocol.registry.stub(
            url: declaredURL.absoluteString,
            StubURLProtocol.Stub(statusCode: 200, headers: ["Content-Type": "text/html", "Content-Length": "500"], body: Data("small".utf8))
        )
        await expectNetworkFailure({
            try await limited.fetch(url: declaredURL, headers: [:], request: self.request(retries: 1))
        }) { failure in
            XCTAssertEqual(failure.kind, .responseTooLarge(100))
        }

        // 3) 正好等于上限：允许
        let exactURL = URL(string: "https://books.example.com/exact")!
        StubURLProtocol.registry.stub(url: exactURL.absoluteString, .html(String(repeating: "b", count: 100)))
        let response = try await limited.fetch(url: exactURL, headers: [:], request: request(retries: 0))
        XCTAssertEqual(response.data.count, 100)
    }

    // MARK: - 重定向

    func testRedirectIsFollowedAndFinalURLIsReported() async throws {
        let from = URL(string: "https://books.example.com/old")!
        let to = URL(string: "https://books.example.com/new")!
        StubURLProtocol.registry.stub(url: from.absoluteString, StubURLProtocol.Stub(redirectTo: to))
        StubURLProtocol.registry.stub(url: to.absoluteString, .html("moved here"))

        let response = try await client.fetch(url: from, headers: [:], request: request(retries: 0))
        XCTAssertEqual(response.finalURL, to)
        XCTAssertEqual(String(decoding: response.data, as: UTF8.self), "moved here")
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [from.absoluteString, to.absoluteString])
    }

    // MARK: - 取消

    func testCancellationIsClassifiedAsCancelledAndNotRetried() async {
        let url = URL(string: "https://books.example.com/slow")!
        let slow = StubURLProtocol.Stub(statusCode: 200, headers: ["Content-Type": "text/html"], body: Data("late".utf8), delay: 1.0)
        StubURLProtocol.registry.stub(url: url.absoluteString, slow)

        let client = self.client!
        let task = Task { () -> HTTPResponse in
            try await client.fetch(url: url, headers: [:], request: SourceRequest(timeoutSeconds: 5, retries: 2, minIntervalMs: 0))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let result = await task.result

        switch result {
        case .success:
            XCTFail("取消后不应成功返回")
        case let .failure(error):
            guard let appError = error as? AppError, case let .network(failure) = appError else {
                return XCTFail("应为 AppError.network，实际 \(error)")
            }
            XCTAssertEqual(failure.kind, .cancelled)
        }
        // 取消不触发重试
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
    }

    // MARK: - 闸门（限速器 / 请求预算）

    func testGateRunsForEveryAttemptIncludingRetries() async throws {
        let url = URL(string: "https://books.example.com/gated")!
        StubURLProtocol.registry.stubSequence(url: url.absoluteString, [
            .failure(URLError(.timedOut)),
            .json(#"{"ok":true}"#)
        ])
        let budget = RequestBudget(limit: 5)
        let gate = HTTPAttemptGate { _, operation in
            try budget.consume()
            return try await operation()
        }

        let response = try await client.fetch(url: url, headers: [:], request: request(retries: 2), gate: gate)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(budget.count, 2)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 2)
    }

    func testGateErrorsPropagateUnchangedAndAreNotRetried() async {
        let url = URL(string: "https://books.example.com/budget")!
        StubURLProtocol.registry.stub(url: url.absoluteString, .failure(URLError(.timedOut)))
        let tiny = RequestBudget(limit: 1)
        let gate = HTTPAttemptGate { _, operation in
            try tiny.consume()
            return try await operation()
        }

        do {
            _ = try await client.fetch(url: url, headers: [:], request: request(retries: 3), gate: gate)
            XCTFail("应抛出 RequestBudgetExceeded")
        } catch let error as RequestBudgetExceeded {
            XCTAssertEqual(error.limit, 1)
        } catch {
            XCTFail("应抛 RequestBudgetExceeded，实际 \(error)")
        }
        // 第一次尝试消耗预算并超时；重试被闸门拦下 → 不再发请求
        XCTAssertEqual(tiny.count, 1)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
    }

    // MARK: - 错误文案

    func testNetworkErrorDescriptions() {
        XCTAssertEqual(
            AppError.network(NetworkFailure(kind: .httpStatus(403), message: "")).errorDescription,
            "访问受限（HTTP 403）：需要登录或无权访问，本应用不做任何绕过。"
        )
        XCTAssertEqual(
            AppError.network(NetworkFailure(kind: .httpStatus(503), message: "")).errorDescription,
            "服务器错误（HTTP 503），请稍后重试。"
        )
        XCTAssertEqual(
            AppError.network(NetworkFailure(kind: .responseTooLarge(5 * 1024 * 1024), message: "")).errorDescription,
            "响应内容过大（超过 5242880 字节），已停止解析。"
        )
        XCTAssertEqual(
            AppError.network(NetworkFailure(kind: .cancelled, message: "")).errorDescription,
            "请求已取消。"
        )
        XCTAssertEqual(AppError.emptyContent("x").errorDescription, "正文为空或有效内容过少：x")
        XCTAssertEqual(AppError.accessRestricted("y").errorDescription, "访问受限：y")
        XCTAssertEqual(AppError.unsupportedEngine("xpath").errorDescription, "规则需要 xpath 引擎，当前构建未启用（可保存，但无法执行）。")
    }
}
