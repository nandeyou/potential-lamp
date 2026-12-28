import Foundation

/// 一次 HTTP 请求的结果（`HTTPClient.fetch` 只返回 2xx 且未超过大小上限的响应，其余一律抛出 `AppError.network`）。
public struct HTTPResponse: Equatable, Sendable {

    public let data: Data
    /// 跟随重定向后的最终 URL（`HTTPURLResponse.url`）。
    public let finalURL: URL
    public let statusCode: Int
    /// `Content-Type` 响应头原文（交给 `CharsetDecoder` 做 charset 嗅探）。
    public let contentType: String?

    public init(data: Data, finalURL: URL, statusCode: Int, contentType: String?) {
        self.data = data
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.contentType = contentType
    }
}

/// 单次请求的“闸门”（设计方案 3.7 / 5.4）。
///
/// 重试的每一次尝试都会经过闸门，`BookSourceEngine` 用它把每次尝试包进 `RequestScheduler.withSlot`（单源限速 + 全局并发 ≤ 3）
/// 并消耗 `RequestBudget`（测试书源最多 4 次请求）。默认 `.passthrough` 直接执行。
public struct HTTPAttemptGate: Sendable {

    public typealias Operation = @Sendable () async throws -> HTTPResponse
    public typealias Run = @Sendable (_ attempt: Int, _ operation: Operation) async throws -> HTTPResponse

    private let runClosure: Run

    public init(run: @escaping Run) {
        self.runClosure = run
    }

    public func run(attempt: Int, operation: @escaping Operation) async throws -> HTTPResponse {
        try await runClosure(attempt, operation)
    }

    /// 不做任何限速/预算控制的直通闸门。
    public static let passthrough = HTTPAttemptGate { _, operation in
        try await operation()
    }
}

/// 书源 HTTP 客户端（`URLSession` + async/await，设计方案 3.1 / 3.7 / 5.4）。
///
/// 只做**单次尝试**的职责：严格 HTTPS 闸门、请求头构造（黑名单过滤、`headers.User-Agent` 优先）、超时、
/// 重定向跟随（最终 URL 取 `response.url`）、响应大小上限（默认 5 MB）、错误分类（`.offline` / `.timeout` / `.atsBlocked` /
/// `.httpStatus` / `.responseTooLarge` / `.cancelled` / `.other`）与按配置重试（仅超时与 5xx；404 / 403 / 429 / 取消 / 解析失败不重试）。
///
/// 不维护登录态：不读写 Cookie（`httpShouldSetCookies = false`、`httpCookieAcceptPolicy = .never`），不做任何验证码/付费绕过。
/// 每次尝试都通过 `gate` 执行，重试同样受限速器与请求预算约束。
public final class HTTPClient: @unchecked Sendable {

    public struct Configuration: Sendable {
        /// 是否允许明文 HTTP 请求（对应构建开关 `ALLOW_INSECURE_HTTP_SOURCES`，默认严格 HTTPS 模式为 false）。
        public var allowsInsecureHTTP: Bool
        /// 响应体大小上限（字节），默认 5 MB（设计方案 1.6 限额）。
        public var maximumResponseBytes: Int
        /// 重试退避基数（秒）：第 n 次重试前等待 n × `retryBaseDelay`。
        public var retryBaseDelay: TimeInterval

        public init(
            allowsInsecureHTTP: Bool = false,
            maximumResponseBytes: Int = 5 * 1024 * 1024,
            retryBaseDelay: TimeInterval = 0.5
        ) {
            self.allowsInsecureHTTP = allowsInsecureHTTP
            self.maximumResponseBytes = maximumResponseBytes
            self.retryBaseDelay = retryBaseDelay
        }
    }

    /// 不允许由书源注入的请求头（小写比较，设计方案 3.7）。
    public static let forbiddenHeaderNames: Set<String> = [
        "host", "content-length", "connection", "transfer-encoding", "proxy-connection"
    ]

    private let session: URLSession
    public let configuration: Configuration

    /// - Parameters:
    ///   - configuration: 严格 HTTPS / 响应上限 / 重试退避。
    ///   - session: 仅测试注入（`URLProtocol` 桩）；nil 时创建不持久化 Cookie 与缓存的 ephemeral 会话。
    public init(configuration: Configuration = Configuration(), session: URLSession? = nil) {
        self.configuration = configuration
        if let session {
            self.session = session
        } else {
            let sessionConfiguration = URLSessionConfiguration.ephemeral
            sessionConfiguration.httpShouldSetCookies = false
            sessionConfiguration.httpCookieAcceptPolicy = .never
            sessionConfiguration.httpCookieStorage = nil
            sessionConfiguration.requestCachePolicy = .reloadIgnoringLocalCacheData
            sessionConfiguration.urlCache = nil
            sessionConfiguration.timeoutIntervalForRequest = TimeInterval(SourceRequestDefaults.timeoutSecondsRange.upperBound)
            self.session = URLSession(configuration: sessionConfiguration)
        }
    }

    // MARK: - 入口

    /// 发起请求（含按配置重试）。
    ///
    /// - Throws: `AppError.network`（网络/超时/ATS/HTTP 状态/超限/取消）、`AppError.parsing`（非 http/https 或缺少主机）；
    ///   `gate` 抛出的其它错误（如请求预算耗尽）原样抛出且不重试。
    public func fetch(
        url: URL,
        headers: [String: String],
        request: SourceRequest,
        gate: HTTPAttemptGate = .passthrough
    ) async throws -> HTTPResponse {
        try validate(url)
        let urlRequest = Self.makeRequest(url: url, headers: headers, request: request)
        let retries = max(0, min(request.retries, SourceRequestDefaults.retriesRange.upperBound))
        let maxAttempts = retries + 1

        for attempt in 0..<maxAttempts {
            if Task.isCancelled {
                throw AppError.network(NetworkFailure(kind: .cancelled, url: url.absoluteString, message: "请求已取消"))
            }
            if attempt > 0 {
                let delay = configuration.retryBaseDelay * Double(attempt)
                if delay > 0 {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        throw AppError.network(NetworkFailure(kind: .cancelled, url: url.absoluteString, message: "请求已取消"))
                    }
                }
            }
            do {
                return try await gate.run(attempt: attempt) { [self] in
                    try await self.fetchOnce(urlRequest, originalURL: url)
                }
            } catch let error as AppError {
                if Self.isRetryable(error), attempt + 1 < maxAttempts {
                    continue
                }
                throw error
            } catch is CancellationError {
                throw AppError.network(NetworkFailure(kind: .cancelled, url: url.absoluteString, message: "请求已取消"))
            } catch {
                // 闸门抛出的其它错误（例如请求预算耗尽）：原样抛出，不重试
                throw error
            }
        }
        // 循环内必然 return 或 throw；仅为满足编译器
        throw AppError.network(NetworkFailure(kind: .other, url: url.absoluteString, message: "请求失败"))
    }

    // MARK: - 单次尝试

    private func fetchOnce(_ urlRequest: URLRequest, originalURL: URL) async throws -> HTTPResponse {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError {
            throw Self.map(urlError: error, url: originalURL)
        } catch is CancellationError {
            throw AppError.network(NetworkFailure(kind: .cancelled, url: originalURL.absoluteString, message: "请求已取消"))
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain {
                throw Self.map(urlError: URLError(URLError.Code(rawValue: nsError.code)), url: originalURL)
            }
            throw AppError.network(NetworkFailure(kind: .other, url: originalURL.absoluteString, message: error.localizedDescription))
        }

        guard let http = response as? HTTPURLResponse else {
            throw AppError.network(NetworkFailure(kind: .other, url: originalURL.absoluteString, message: "响应不是 HTTP 响应"))
        }
        let finalURL = http.url ?? originalURL
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        let status = http.statusCode

        guard (200...299).contains(status) else {
            throw AppError.network(NetworkFailure(kind: .httpStatus(status), url: finalURL.absoluteString, message: "HTTP \(status)"))
        }
        // 先看声明长度，避免无谓下载；再看实际字节数（服务端可能不返回 Content-Length 或谎报）
        if let lengthText = http.value(forHTTPHeaderField: "Content-Length"),
           let declared = Int(lengthText),
           declared > configuration.maximumResponseBytes {
            throw AppError.network(NetworkFailure(
                kind: .responseTooLarge(configuration.maximumResponseBytes),
                url: finalURL.absoluteString,
                message: "响应声明长度 \(declared) 字节超过上限"
            ))
        }
        if data.count > configuration.maximumResponseBytes {
            throw AppError.network(NetworkFailure(
                kind: .responseTooLarge(configuration.maximumResponseBytes),
                url: finalURL.absoluteString,
                message: "响应 \(data.count) 字节超过上限"
            ))
        }
        return HTTPResponse(data: data, finalURL: finalURL, statusCode: status, contentType: contentType)
    }

    // MARK: - 请求构造

    /// 协议白名单 + 严格 HTTPS 闸门。
    private func validate(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw AppError.parsing("只允许 http/https 请求：\(url.absoluteString)")
        }
        guard let host = url.host, !host.isEmpty else {
            throw AppError.parsing("URL 缺少主机名：\(url.absoluteString)")
        }
        if scheme == "http" && !configuration.allowsInsecureHTTP {
            // 默认构建（严格 HTTPS 模式）：明文 HTTP 在发出前就被拦截，归为 .atsBlocked。
            // 与 Info.plist 不放开 ATS 时的系统行为一致；系统返回的 NSURLErrorAppTransportSecurityRequiresSecureConnection 同样映射为 .atsBlocked。
            throw AppError.network(NetworkFailure(
                kind: .atsBlocked,
                url: url.absoluteString,
                message: "当前构建仅支持 HTTPS，已拦截不安全的 HTTP 请求"
            ))
        }
    }

    /// 构造 GET 请求：应用书源请求头（过滤黑名单、大小写不敏感）、`headers.User-Agent` 优先于 `request.userAgent`、设置超时。
    static func makeRequest(url: URL, headers: [String: String], request: SourceRequest) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let timeout = min(
            max(request.timeoutSeconds, SourceRequestDefaults.timeoutSecondsRange.lowerBound),
            SourceRequestDefaults.timeoutSecondsRange.upperBound
        )
        urlRequest.timeoutInterval = TimeInterval(timeout)

        var userAgentFromHeaders: String?
        for (name, value) in headers {
            let lower = name.lowercased()
            if forbiddenHeaderNames.contains(lower) {
                continue
            }
            if lower == "user-agent" {
                userAgentFromHeaders = value
                continue
            }
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let userAgent = userAgentFromHeaders, !userAgent.isEmpty {
            urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        } else if let userAgent = request.userAgent, !userAgent.isEmpty {
            urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return urlRequest
    }

    // MARK: - 错误分类与重试策略

    static func map(urlError: URLError, url: URL) -> AppError {
        let kind: NetworkFailure.Kind
        switch urlError.code {
        case .cancelled:
            kind = .cancelled
        case .timedOut:
            kind = .timeout
        case .appTransportSecurityRequiresSecureConnection:
            kind = .atsBlocked
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive:
            kind = .offline
        default:
            kind = .other
        }
        return AppError.network(NetworkFailure(kind: kind, url: url.absoluteString, message: urlError.localizedDescription))
    }

    /// 仅超时与 5xx 重试；404 / 403 / 429 / 取消 / 超限 / 解析失败都不重试（设计方案 3.7 / M2 验收）。
    static func isRetryable(_ error: AppError) -> Bool {
        guard case let .network(failure) = error else { return false }
        switch failure.kind {
        case .timeout:
            return true
        case let .httpStatus(code):
            return (500...599).contains(code)
        default:
            return false
        }
    }
}
