import XCTest
@testable import NovelKit

/// 章节内容服务验收（M3 / 设计方案 RD-06、RD-07、2.5、SH-04）：
/// 缓存优先、命中不联网、在线拉取后清洗并写缓存、失败只记录不写缓存、
/// 书源缺失时已缓存仍可读 / 未缓存报 `.sourceMissing`、仅缓存模式、single-flight、预取下一章。
final class ChapterContentServiceTests: XCTestCase {

    private let detailURL = "https://books.example.com/book/1001"
    private let chapter1URL = "https://books.example.com/book/1001/1.html"
    private let chapter2URL = "https://books.example.com/book/1001/2.html"
    private let chapter3URL = "https://books.example.com/book/1001/3.html"

    private let expectedParagraphs = [
        "夜色像一块被反复擦拭的玻璃，贴在星海小镇的上空。",
        "少年提着一盏旧灯，沿着石阶慢慢走向海边。",
        "潮水一阵一阵地涌上来，把月光揉碎在脚边。",
        "他弯下腰，在潮湿的沙砾间看见一点微弱的蓝光。",
        "那光并不刺眼，却像在等待某个人的到来。"
    ]

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        stubSite()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - 辅助

    private func stubSite() {
        StubURLProtocol.registry.stub(url: chapter1URL, .html(try! Fixture.text("chapter_ads.html")))
        StubURLProtocol.registry.stub(
            url: chapter2URL,
            .html("<html><body><div id=\"chapter-content\"><p>太短了</p></div></body></html>")
        )
        StubURLProtocol.registry.stub(
            url: chapter3URL,
            .html("<html><body><div id=\"chapter-content\"><p>请登录后阅读本章完整内容。</p></div></body></html>")
        )
    }

    private func makeEngine() -> BookSourceEngine {
        let client = HTTPClient(
            configuration: HTTPClient.Configuration(retryBaseDelay: 0.005),
            session: StubURLProtocol.makeSession()
        )
        return BookSourceEngine(client: client, scheduler: RequestScheduler())
    }

    private func exampleSource() throws -> BookSource {
        var object = try SourceTestSupport.exampleDictionary()
        var request = object["request"] as? [String: Any] ?? [:]
        request["minIntervalMs"] = 0
        object["request"] = request
        return try SourceNormalizer.prepare(jsonText: try SourceTestSupport.jsonString(object), now: 1000)
    }

    private struct Env {
        let database: AppDatabase
        let books: BookRepository
        let chapters: ChapterRepository
        let caches: CacheRepository
        let sources: BookSourceRepository
        let service: ChapterContentService
    }

    private func makeEnv(linkToSource: Bool = true) throws -> Env {
        let database = try AppDatabase.inMemory()
        let sources = BookSourceRepository(writer: database.writer)
        let books = BookRepository(writer: database.writer)
        let chapters = ChapterRepository(writer: database.writer)
        let caches = CacheRepository(writer: database.writer)
        let source = try exampleSource()
        _ = try sources.upsert(source)

        let book = Book(
            id: "b1",
            sourceID: linkToSource ? source.id : nil,
            sourceName: source.name,
            detailURL: detailURL,
            tocURL: detailURL,
            title: "星海拾遗",
            author: "林间客",
            intro: "简介",
            coverURL: nil,
            coverPath: nil,
            totalChapters: 3,
            latestChapterTitle: "第三章 归途",
            createdAt: 1_000,
            updatedAt: 1_000,
            lastOpenedAt: nil
        )
        let chapterList = [
            Chapter(id: "c1", bookID: "b1", index: 0, title: "第一章 旧灯", url: chapter1URL),
            Chapter(id: "c2", bookID: "b1", index: 1, title: "第二章 潮声", url: chapter2URL),
            Chapter(id: "c3", bookID: "b1", index: 2, title: "第三章 归途", url: chapter3URL)
        ]
        try books.add(book, chapters: chapterList)

        let service = ChapterContentService(
            engine: makeEngine(),
            books: books,
            chapters: chapters,
            caches: caches,
            sources: sources
        )
        return Env(
            database: database,
            books: books,
            chapters: chapters,
            caches: caches,
            sources: sources,
            service: service
        )
    }

    // MARK: - 缓存未命中：拉取 + 清洗 + 写缓存

    func testCacheMissFetchesParsesStoresAndReturnsParagraphs() async throws {
        let env = try makeEnv()
        let loaded = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 5_000)

        XCTAssertFalse(loaded.fromCache)
        XCTAssertEqual(loaded.paragraphs, expectedParagraphs)
        XCTAssertEqual(loaded.content, expectedParagraphs.joined(separator: "\n"))

        let cache = try XCTUnwrap(try env.caches.fetch(chapterID: "c1"))
        XCTAssertEqual(cache.content, expectedParagraphs.joined(separator: "\n"))
        XCTAssertEqual(cache.charCount, cache.content.utf16.count)
        XCTAssertEqual(cache.byteSize, cache.content.utf8.count)
        XCTAssertEqual(cache.createdAt, 5_000)
        XCTAssertEqual(cache.lastAccessedAt, 5_000)
        XCTAssertEqual(cache.bookID, "b1")

        let chapter = try XCTUnwrap(try env.chapters.fetch(id: "c1"))
        XCTAssertEqual(chapter.cacheState, .cached)
        XCTAssertEqual(chapter.cachedChars, cache.charCount)
        XCTAssertEqual(chapter.cachedAt, 5_000)
        XCTAssertNil(chapter.lastError)

        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [chapter1URL])
        let inFlight = await env.service.inFlightCount()
        XCTAssertEqual(inFlight, 0)
    }

    // MARK: - 缓存命中：不联网、更新 last_accessed_at

    func testCacheHitDoesNotHitNetworkAndUpdatesLastAccessedAt() async throws {
        let env = try makeEnv()
        _ = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 5_000)
        StubURLProtocol.reset()

        let again = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 6_000)
        XCTAssertTrue(again.fromCache)
        XCTAssertEqual(again.paragraphs, expectedParagraphs)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)

        let cache = try XCTUnwrap(try env.caches.fetch(chapterID: "c1"))
        XCTAssertEqual(cache.createdAt, 5_000)
        XCTAssertEqual(cache.lastAccessedAt, 6_000)
    }

    // MARK: - 失败：不写缓存，只记录章节失败状态

    func testShortContentFailsAndMarksChapterFailedWithoutCache() async throws {
        let env = try makeEnv()
        await expectAppError({
            _ = try await env.service.loadChapter(bookID: "b1", chapterID: "c2", now: 7_000)
        }) { error in
            guard case let .emptyContent(message) = error else {
                return XCTFail("应为 emptyContent，实际 \(error)")
            }
            XCTAssertTrue(message.contains("20"), message)
        }

        XCTAssertNil(try env.caches.fetch(chapterID: "c2"))
        XCTAssertEqual(try env.caches.count(), 0)
        let chapter = try XCTUnwrap(try env.chapters.fetch(id: "c2"))
        XCTAssertEqual(chapter.cacheState, .failed)
        XCTAssertEqual(chapter.lastAttemptAt, 7_000)
        XCTAssertNotNil(chapter.lastError)
        XCTAssertEqual(chapter.cachedChars, 0)
        XCTAssertNil(chapter.cachedAt)
    }

    func testAccessRestrictedPageIsNotCachedAndMarkedFailed() async throws {
        let env = try makeEnv()
        await expectAppError({
            _ = try await env.service.loadChapter(bookID: "b1", chapterID: "c3", now: 8_000)
        }) { error in
            guard case .accessRestricted = error else {
                return XCTFail("应为 accessRestricted，实际 \(error)")
            }
        }

        XCTAssertNil(try env.caches.fetch(chapterID: "c3"))
        let chapter = try XCTUnwrap(try env.chapters.fetch(id: "c3"))
        XCTAssertEqual(chapter.cacheState, .failed)
        XCTAssertEqual(chapter.lastAttemptAt, 8_000)
        XCTAssertNotNil(chapter.lastError)
    }

    // MARK: - 书源缺失兜底（SH-04）

    func testMissingSourceReturnsSourceMissingAndCachedChapterStillReadable() async throws {
        let env = try makeEnv(linkToSource: false)

        await expectAppError({
            _ = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 9_000)
        }) { error in
            guard case .sourceMissing = error else {
                return XCTFail("应为 sourceMissing，实际 \(error)")
            }
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
        let untouched = try XCTUnwrap(try env.chapters.fetch(id: "c1"))
        XCTAssertEqual(untouched.cacheState, .none)
        XCTAssertNil(untouched.lastError)

        // 已缓存章节在书源缺失时仍可读
        _ = try env.caches.store(chapterID: "c1", content: "已缓存的正文。\n第二段已缓存。", at: 4_000)
        let cached = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 9_500)
        XCTAssertTrue(cached.fromCache)
        XCTAssertEqual(cached.paragraphs, ["已缓存的正文。", "第二段已缓存。"])
        XCTAssertEqual(cached.cache.lastAccessedAt, 9_500)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
    }

    // MARK: - 仅可读缓存模式

    func testAllowNetworkFalseWithoutCacheThrowsOfflineAndDoesNotMarkFailed() async throws {
        let env = try makeEnv()
        await expectNetworkFailure({
            _ = try await env.service.loadChapter(bookID: "b1", chapterID: "c1", allowNetwork: false, now: 3_000)
        }) { failure in
            XCTAssertEqual(failure.kind, .offline)
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
        XCTAssertEqual(try env.caches.count(), 0)
        let chapter = try XCTUnwrap(try env.chapters.fetch(id: "c1"))
        XCTAssertEqual(chapter.cacheState, .none)
        XCTAssertNil(chapter.lastError)
    }

    // MARK: - single-flight

    func testConcurrentLoadsForSameChapterAreDeduplicated() async throws {
        let env = try makeEnv()
        let html = try Fixture.text("chapter_ads.html")
        StubURLProtocol.registry.stub(
            url: chapter1URL,
            StubURLProtocol.Stub(
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8),
                delay: 0.2
            )
        )

        async let first = env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 5_000)
        async let second = env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 5_000)
        async let third = env.service.loadChapter(bookID: "b1", chapterID: "c1", now: 5_000)
        let firstResult = try await first
        let secondResult = try await second
        let thirdResult = try await third
        let results = [firstResult, secondResult, thirdResult]

        XCTAssertEqual(results.map(\.content), Array(repeating: expectedParagraphs.joined(separator: "\n"), count: 3))
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 1)
        XCTAssertEqual(try env.caches.count(), 1)
        let inFlight = await env.service.inFlightCount()
        XCTAssertEqual(inFlight, 0)
    }

    // MARK: - 预取

    func testPrefetchNextChapterFetchesAndCachesNextValidChapter() async throws {
        let env = try makeEnv()
        // 让第二章也有完整正文
        StubURLProtocol.registry.stub(url: chapter2URL, .html(try Fixture.text("chapter_ads.html")))

        let prefetched = await env.service.prefetchNextChapter(bookID: "b1", currentChapterIndex: 0, now: 8_000)
        let loaded = try XCTUnwrap(prefetched)
        XCTAssertEqual(loaded.chapter.id, "c2")
        XCTAssertFalse(loaded.fromCache)
        XCTAssertEqual(loaded.paragraphs, expectedParagraphs)
        XCTAssertNotNil(try env.caches.fetch(chapterID: "c2"))
        XCTAssertEqual(StubURLProtocol.registry.requestURLs(), [chapter2URL])
    }

    func testPrefetchNextChapterReturnsNilAtEndAndSwallowsFailure() async throws {
        let env = try makeEnv()
        let atEnd = await env.service.prefetchNextChapter(bookID: "b1", currentChapterIndex: 2, now: 8_000)
        XCTAssertNil(atEnd)
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)

        // 第二章默认是“太短了”，预取失败应返回 nil 并记录章节失败，不抛错
        let failed = await env.service.prefetchNextChapter(bookID: "b1", currentChapterIndex: 0, now: 8_100)
        XCTAssertNil(failed)
        let chapter = try XCTUnwrap(try env.chapters.fetch(id: "c2"))
        XCTAssertEqual(chapter.cacheState, .failed)
        XCTAssertEqual(try env.caches.count(), 0)
    }

    // MARK: - 章节不存在

    func testUnknownChapterOrWrongBookThrowsNotFound() async throws {
        let env = try makeEnv()
        await expectAppError({
            _ = try await env.service.loadChapter(bookID: "b1", chapterID: "no-such-chapter", now: 1_000)
        }) { error in
            guard case let .notFound(entity, id) = error else {
                return XCTFail("应为 notFound，实际 \(error)")
            }
            XCTAssertEqual(entity, "chapter")
            XCTAssertEqual(id, "no-such-chapter")
        }
        await expectAppError({
            _ = try await env.service.loadChapter(bookID: "other-book", chapterID: "c1", now: 1_000)
        }) { error in
            guard case .notFound = error else {
                return XCTFail("应为 notFound，实际 \(error)")
            }
        }
        XCTAssertEqual(StubURLProtocol.registry.requests().count, 0)
    }
}
