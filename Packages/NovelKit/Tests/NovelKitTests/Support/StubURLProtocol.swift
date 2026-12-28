import Foundation

/// 可编程的 `URLProtocol` 桩：记录每个请求并按 URL（精确 / 最长前缀 / 序列 / 兜底）返回预设响应，不访问真实网络。
///
/// 用法：`StubURLProtocol.reset()` → 注册桩 → `HTTPClient(configuration: ..., session: StubURLProtocol.makeSession())`。
final class StubURLProtocol: URLProtocol {

    // MARK: - 桩响应

    struct Stub {
        var statusCode: Int
        var headers: [String: String]
        var body: Data
        /// 非 nil 时以该错误失败（如 `URLError(.timedOut)`、`URLError(.appTransportSecurityRequiresSecureConnection)`）。
        var error: Error?
        /// 非 nil 时返回 302 重定向到该地址（目标地址需另注册桩）。
        var redirectTo: URL?
        /// 响应前延迟（秒），用于取消测试。
        var delay: TimeInterval

        init(
            statusCode: Int = 200,
            headers: [String: String] = ["Content-Type": "text/html; charset=utf-8"],
            body: Data = Data(),
            error: Error? = nil,
            redirectTo: URL? = nil,
            delay: TimeInterval = 0
        ) {
            self.statusCode = statusCode
            self.headers = headers
            self.body = body
            self.error = error
            self.redirectTo = redirectTo
            self.delay = delay
        }

        static func html(_ text: String, status: Int = 200, contentType: String = "text/html; charset=utf-8") -> Stub {
            Stub(statusCode: status, headers: ["Content-Type": contentType], body: Data(text.utf8))
        }

        static func json(_ text: String, status: Int = 200) -> Stub {
            Stub(statusCode: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: Data(text.utf8))
        }

        static func data(_ data: Data, status: Int = 200, contentType: String? = nil) -> Stub {
            var headers: [String: String] = [:]
            if let contentType {
                headers["Content-Type"] = contentType
            }
            return Stub(statusCode: status, headers: headers, body: data)
        }

        static func failure(_ error: Error, delay: TimeInterval = 0) -> Stub {
            Stub(error: error, delay: delay)
        }
    }

    // MARK: - 注册表

    final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var exact: [String: Stub] = [:]
        private var sequences: [String: [Stub]] = [:]
        private var prefixStubs: [(prefix: String, stub: Stub)] = []
        private var fallback: ((URLRequest) -> Stub)?
        private var recorded: [URLRequest] = []

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            exact = [:]
            sequences = [:]
            prefixStubs = []
            fallback = nil
            recorded = []
        }

        /// 精确匹配 URL 的固定响应。
        func stub(url: String, _ stub: Stub) {
            lock.lock()
            defer { lock.unlock() }
            exact[url] = stub
        }

        /// 精确匹配 URL 的顺序响应：每次请求取队首；取完后继续重复最后一个。
        func stubSequence(url: String, _ stubs: [Stub]) {
            guard !stubs.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            sequences[url] = stubs
        }

        /// 最长前缀匹配（用于同一域名下多个未逐一列举的 URL）。
        func stub(prefix: String, _ stub: Stub) {
            lock.lock()
            defer { lock.unlock() }
            prefixStubs.append((prefix, stub))
        }

        func setFallback(_ handler: @escaping (URLRequest) -> Stub) {
            lock.lock()
            defer { lock.unlock() }
            fallback = handler
        }

        func next(for request: URLRequest) -> Stub? {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            let url = request.url?.absoluteString ?? ""
            if var queue = sequences[url], let first = queue.first {
                if queue.count > 1 {
                    queue.removeFirst()
                    sequences[url] = queue
                    return first
                }
                // 只剩最后一个时保留它（后续请求重复最后一个）
                return first
            }
            if let stub = exact[url] {
                return stub
            }
            let sorted = prefixStubs.sorted { $0.prefix.count > $1.prefix.count }
            for entry in sorted where url.hasPrefix(entry.prefix) {
                return entry.stub
            }
            return fallback?(request)
        }

        func requests() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func requestURLs() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return recorded.compactMap { $0.url?.absoluteString }
        }
    }

    static let registry = Registry()

    static func reset() {
        registry.reset()
    }

    /// 生成挂载本桩的 ephemeral `URLSession`（供 `HTTPClient(session:)` 注入）。
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    // MARK: - URLProtocol

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let stub = StubURLProtocol.registry.next(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if let error = stub.error {
            if stub.delay > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay) { [weak self] in
                    guard let self else { return }
                    self.client?.urlProtocol(self, didFailWithError: error)
                }
            } else {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }
        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay) { [weak self] in
                self?.deliver(stub, url: url)
            }
            return
        }
        deliver(stub, url: url)
    }

    override func stopLoading() {
        // 桩没有需要中断的 IO；取消由 URLSession 侧处理。
    }

    private func deliver(_ stub: Stub, url: URL) {
        if let target = stub.redirectTo {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var newRequest = request
            newRequest.url = target
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: response)
            return
        }
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
