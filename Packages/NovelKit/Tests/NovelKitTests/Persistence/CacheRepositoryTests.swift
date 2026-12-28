import XCTest
import GRDB
@testable import NovelKit

/// 缓存仓储验收（M1 批次 2b）。
/// 覆盖：store 的派生字段计算与正文规范化、单事务同步章节缓存状态、覆盖保留 created_at、失败写入不改动数据、
/// 命中读取只更新 last_accessed_at、统计。
/// 按书/全部清除只动 cache 与 chapter.cache_state 的语义见 `CascadeInvariantTests`。
final class CacheRepositoryTests: XCTestCase {

    /// 书源 s1 + 书 b1（2 章：b1-c0、b1-c1）。
    private func makeSeeded() throws -> (database: AppDatabase, cache: CacheRepository, chapters: ChapterRepository) {
        let database = try AppDatabase.inMemory()
        try seedBookSource(database, id: "s1")
        try seedTestBook(database, id: "b1", chapterCount: 2)
        return (
            database,
            CacheRepository(writer: database.writer),
            ChapterRepository(writer: database.writer)
        )
    }

    // MARK: - 1. store：派生字段 + 正文规范化 + 章节状态同步

    func testStoreComputesDerivedFieldsNormalizesContentAndUpdatesChapter() throws {
        let env = try makeSeeded()
        let cache = env.cache

        // 含 CRLF 与空行的输入：入库时规范化为段落以单个 \n 连接、无空行
        let stored = try cache.store(chapterID: "b1-c0", content: "第一段。\n\n第二段\r\n第三段", at: 100)

        // 期望值由外部工具计算：规范正文 "第一段。\n第二段\n第三段" 的 UTF-16 长度 12、UTF-8 字节数 32、SHA-256 小写十六进制
        XCTAssertEqual(stored.chapterID, "b1-c0")
        XCTAssertEqual(stored.bookID, "b1")
        XCTAssertEqual(stored.content, "第一段。\n第二段\n第三段")
        XCTAssertEqual(stored.charCount, 12)
        XCTAssertEqual(stored.byteSize, 32)
        XCTAssertEqual(stored.contentHash, "27fd078c4dfae8902ee0c1fadbfd6258961528d3beed1e52fae6ab6b8f1bb5bd")
        XCTAssertEqual(stored.createdAt, 100)
        XCTAssertEqual(stored.lastAccessedAt, 100)
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0"), stored, "落库内容与返回值一致")

        // 章节状态同步（等价于 markCached）
        let chapter = try env.chapters.fetch(id: "b1-c0")
        XCTAssertEqual(chapter?.cacheState, .cached)
        XCTAssertEqual(chapter?.cachedChars, 12)
        XCTAssertEqual(chapter?.cachedAt, 100)
        XCTAssertEqual(chapter?.lastAttemptAt, 100)
        XCTAssertNil(chapter?.lastError)

        // 其它章节与统计
        let untouched = try env.chapters.fetch(id: "b1-c1")
        XCTAssertEqual(untouched?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(untouched?.cachedChars, 0)
        XCTAssertNil(untouched?.cachedAt)
        XCTAssertNil(try cache.fetch(chapterID: "b1-c1"))
        XCTAssertEqual(try cache.count(), 1)
        XCTAssertEqual(try cache.count(bookID: "b1"), 1)
        XCTAssertEqual(try cache.count(bookID: "b-other"), 0)
        XCTAssertEqual(try cache.totalBytes(), 32)

        // 纯 ASCII 正文的哈希与长度（外部已知向量）
        let ascii = try cache.store(chapterID: "b1-c1", content: "abc", at: 200)
        XCTAssertEqual(ascii.content, "abc")
        XCTAssertEqual(ascii.charCount, 3)
        XCTAssertEqual(ascii.byteSize, 3)
        XCTAssertEqual(ascii.contentHash, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(try cache.count(), 2)
        XCTAssertEqual(try cache.totalBytes(), 35)
    }

    // MARK: - 2. 覆盖写入：保留 created_at、清空 last_error

    func testStoreClearsPreviousErrorOnStoreAndPreservesCreatedAtWhenOverwriting() throws {
        let env = try makeSeeded()
        let cache = env.cache
        let chapters = env.chapters

        try chapters.markFailed(chapterID: "b1-c0", error: "超时", at: 50)
        XCTAssertEqual(try chapters.fetch(id: "b1-c0")?.lastError, "超时")

        let first = try cache.store(chapterID: "b1-c0", content: "第一段。\n第二段\n第三段", at: 100)
        XCTAssertNil(try chapters.fetch(id: "b1-c0")?.lastError, "成功写入后必须清空 last_error")
        XCTAssertEqual(try chapters.fetch(id: "b1-c0")?.lastAttemptAt, 100)

        // 覆盖：created_at 保留首次值，内容/长度/哈希/last_accessed_at 以本次为准
        let second = try cache.store(chapterID: "b1-c0", content: "新正文第一段。\n新正文第二段。", at: 200)
        XCTAssertNotEqual(second.content, first.content)
        XCTAssertEqual(second.createdAt, 100, "覆盖已有缓存时保留首次缓存时间")
        XCTAssertEqual(second.lastAccessedAt, 200)
        XCTAssertEqual(second.charCount, "新正文第一段。\n新正文第二段。".utf16.count)
        XCTAssertEqual(second.byteSize, "新正文第一段。\n新正文第二段。".utf8.count)
        XCTAssertEqual(try cache.count(), 1, "一章仍只有一行缓存")
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0"), second)

        let chapter = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(chapter?.cacheState, .cached)
        XCTAssertEqual(chapter?.cachedChars, second.charCount)
        XCTAssertEqual(chapter?.cachedAt, 200)
        XCTAssertEqual(chapter?.lastAttemptAt, 200)
        XCTAssertNil(chapter?.lastError)
    }

    // MARK: - 3. 失败写入不留下任何变更

    func testStoreFailuresLeaveCacheAndChapterUntouched() throws {
        let env = try makeSeeded()
        let cache = env.cache
        let chapters = env.chapters

        // 章节不存在
        XCTAssertThrowsError(try cache.store(chapterID: "missing", content: "正文", at: 100)) { error in
            assertNotFoundError(error, entity: "chapter", id: "missing")
        }

        // 正文为空 / 仅空白 / 仅空行
        for invalid in ["", "   ", "\n\n", " \n \r\n \t "] {
            XCTAssertThrowsError(try cache.store(chapterID: "b1-c0", content: invalid, at: 100)) { error in
                assertValidationError(error, pointer: "content")
            }
        }

        // 超过 2 MB 上限（UTF-8）
        let tooLarge = String(repeating: "a", count: CacheRepository.maxContentBytes + 1)
        XCTAssertThrowsError(try cache.store(chapterID: "b1-c0", content: tooLarge, at: 100)) { error in
            assertValidationError(error, pointer: "content")
        }

        // 全部被拒后：没有缓存行，章节仍为未缓存
        XCTAssertEqual(try cache.count(), 0)
        XCTAssertEqual(try cache.totalBytes(), 0)
        XCTAssertNil(try cache.fetch(chapterID: "b1-c0"))
        let untouched = try chapters.fetch(id: "b1-c0")
        XCTAssertEqual(untouched?.cacheState, ChapterCacheState.none)
        XCTAssertEqual(untouched?.cachedChars, 0)
        XCTAssertNil(untouched?.cachedAt)
        XCTAssertNil(untouched?.lastAttemptAt)
        XCTAssertNil(untouched?.lastError)

        // 已有缓存时失败的覆盖：原缓存与章节状态保持原样
        let original = try cache.store(chapterID: "b1-c0", content: "第一段。\n第二段\n第三段", at: 100)
        let chapterBefore = try chapters.fetch(id: "b1-c0")
        XCTAssertThrowsError(try cache.store(chapterID: "b1-c0", content: "  \n  ", at: 200)) { error in
            assertValidationError(error, pointer: "content")
        }
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0"), original)
        XCTAssertEqual(try chapters.fetch(id: "b1-c0"), chapterBefore)

        // 恰好等于 2 MB 上限：允许写入（边界）
        let atLimit = String(repeating: "a", count: CacheRepository.maxContentBytes)
        let stored = try cache.store(chapterID: "b1-c1", content: atLimit, at: 300)
        XCTAssertEqual(stored.byteSize, CacheRepository.maxContentBytes)
    }

    // MARK: - 4. 命中读取：只更新 last_accessed_at

    func testFetchHitUpdatesOnlyLastAccessedAtAndMissingReturnsNil() throws {
        let env = try makeSeeded()
        let cache = env.cache
        let chapters = env.chapters

        let stored = try cache.store(chapterID: "b1-c0", content: "第一段。\n第二段\n第三段", at: 100)
        let chapterBefore = try chapters.fetch(id: "b1-c0")

        // 普通读取不改 last_accessed_at
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0")?.lastAccessedAt, 100)

        // 命中读取：last_accessed_at 更新为命中时间，其余列（含 created_at）不变
        let hit = try cache.fetchHit(chapterID: "b1-c0", at: 300)
        XCTAssertEqual(hit?.lastAccessedAt, 300)
        XCTAssertEqual(hit?.createdAt, 100)
        XCTAssertEqual(hit?.content, stored.content)
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0")?.lastAccessedAt, 300, "命中写入已落库")

        // 只改 cache.last_accessed_at：章节行、缓存其余列都不变
        XCTAssertEqual(try chapters.fetch(id: "b1-c0"), chapterBefore)
        var expected = stored
        expected.lastAccessedAt = 300
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0"), expected)

        // 同时间再次命中：结果稳定
        XCTAssertEqual(try cache.fetchHit(chapterID: "b1-c0", at: 300), expected)

        // 未命中：返回 nil，不产生任何行
        XCTAssertNil(try cache.fetchHit(chapterID: "missing", at: 400))
        XCTAssertNil(try cache.fetchHit(chapterID: "b1-c1", at: 400))
        XCTAssertEqual(try cache.count(), 1)
        XCTAssertEqual(try cache.fetch(chapterID: "b1-c0")?.lastAccessedAt, 300, "未命中不触碰已有缓存")
    }
}
