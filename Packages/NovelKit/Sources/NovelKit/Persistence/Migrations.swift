import Foundation
import GRDB

/// 数据库迁移定义（设计方案 2.6 / 2.3）。
///
/// 约定：
/// - 迁移标识写入 GRDB 的 `grdb_migrations` 表，发布后不可改名；
/// - `v1_initial` 发布后不得再改其语句，任何结构变更一律通过新增迁移（`v2_...`）完成；
/// - GRDB 会在每个迁移外层自动开启事务，任一句失败整体回滚。
public enum NovelReaderMigrations {

    /// 首个迁移标识。
    public static let v1Initial = "v1_initial"

    /// 全局迁移器。
    public static let migrator: DatabaseMigrator = makeMigrator()

    public static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration(v1Initial) { db in
            for statement in v1InitialStatements {
                try db.execute(sql: statement)
            }
        }
        return migrator
    }

    // MARK: - v1_initial DDL

    /// 表名与设计方案 2.3 的对应关系：
    /// Book → book、BookSource → book_source、Chapter → chapter、Cache → cache、
    /// ReadingProgress → reading_progress、ListeningProgress → listening_progress、
    /// ReadingHistory → reading_history。
    ///
    /// 说明：
    /// - 布尔列用 INTEGER 0/1，并加 CHECK；枚举列用受约束的 TEXT。
    /// - `book` 的 `UNIQUE(source_id, detail_url)` 在 `source_id` 为 NULL 时不生效（SQLite 中 NULL 互不相等），
    ///   “无源书”的幂等由应用层按 `detail_url` 处理，与设计方案 2.3 一致。
    /// - `chapter` 的 `UNIQUE(book_id, idx)` 与 `UNIQUE(book_id, url)` 已隐含以 `book_id` 开头的索引，
    ///   不再重复建同前缀索引；`(book_id, cache_state)` 单独建索引。
    static let v1InitialStatements: [String] = [

        // 1) book_source：书源
        """
        CREATE TABLE book_source (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
            schema_version INTEGER NOT NULL,
            charset TEXT NOT NULL CHECK (charset IN ('auto', 'utf-8', 'gbk', 'gb18030')),
            query_charset TEXT CHECK (query_charset IS NULL OR query_charset IN ('utf-8', 'gbk', 'gb18030')),
            base_url TEXT NOT NULL,
            search_url TEXT NOT NULL,
            headers_json TEXT NOT NULL,
            request_json TEXT NOT NULL,
            rules_json TEXT NOT NULL,
            raw_json TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            last_tested_at REAL,
            last_test_ok INTEGER CHECK (last_test_ok IS NULL OR last_test_ok IN (0, 1)),
            last_error TEXT
        )
        """,
        """
        CREATE INDEX idx_book_source_enabled ON book_source (enabled)
        """,

        // 2) book：书架条目
        """
        CREATE TABLE book (
            id TEXT PRIMARY KEY NOT NULL,
            source_id TEXT REFERENCES book_source (id) ON DELETE SET NULL,
            source_name TEXT NOT NULL,
            detail_url TEXT NOT NULL,
            toc_url TEXT,
            title TEXT NOT NULL,
            author TEXT,
            intro TEXT,
            cover_url TEXT,
            cover_path TEXT,
            total_chapters INTEGER NOT NULL DEFAULT 0 CHECK (total_chapters >= 0),
            latest_chapter_title TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            last_opened_at REAL,
            UNIQUE (source_id, detail_url)
        )
        """,
        """
        CREATE INDEX idx_book_last_opened_at ON book (last_opened_at DESC)
        """,

        // 3) chapter：章节
        """
        CREATE TABLE chapter (
            id TEXT PRIMARY KEY NOT NULL,
            book_id TEXT NOT NULL REFERENCES book (id) ON DELETE CASCADE,
            idx INTEGER NOT NULL CHECK (idx >= 0),
            title TEXT NOT NULL,
            url TEXT NOT NULL,
            cache_state TEXT NOT NULL DEFAULT 'none' CHECK (cache_state IN ('none', 'cached', 'failed')),
            cached_chars INTEGER NOT NULL DEFAULT 0 CHECK (cached_chars >= 0),
            cached_at REAL,
            last_attempt_at REAL,
            last_error TEXT,
            UNIQUE (book_id, idx),
            UNIQUE (book_id, url)
        )
        """,
        """
        CREATE INDEX idx_chapter_book_cache_state ON chapter (book_id, cache_state)
        """,

        // 4) cache：章节正文缓存
        """
        CREATE TABLE cache (
            chapter_id TEXT PRIMARY KEY NOT NULL REFERENCES chapter (id) ON DELETE CASCADE,
            book_id TEXT NOT NULL REFERENCES book (id) ON DELETE CASCADE,
            content TEXT NOT NULL,
            char_count INTEGER NOT NULL CHECK (char_count >= 0),
            byte_size INTEGER NOT NULL CHECK (byte_size >= 0),
            content_hash TEXT NOT NULL,
            created_at REAL NOT NULL,
            last_accessed_at REAL NOT NULL
        )
        """,
        """
        CREATE INDEX idx_cache_book_id ON cache (book_id)
        """,
        """
        CREATE INDEX idx_cache_last_accessed_at ON cache (last_accessed_at)
        """,

        // 5) reading_progress：统一当前位置（chapter_id 为逻辑引用，不设外键）
        """
        CREATE TABLE reading_progress (
            book_id TEXT PRIMARY KEY NOT NULL REFERENCES book (id) ON DELETE CASCADE,
            chapter_id TEXT NOT NULL,
            chapter_index INTEGER NOT NULL CHECK (chapter_index >= 0),
            paragraph_index INTEGER NOT NULL CHECK (paragraph_index >= 0),
            char_offset INTEGER NOT NULL DEFAULT 0 CHECK (char_offset >= 0),
            percent REAL NOT NULL DEFAULT 0 CHECK (percent >= 0.0 AND percent <= 1.0),
            last_mode TEXT NOT NULL DEFAULT 'read' CHECK (last_mode IN ('read', 'listen')),
            updated_at REAL NOT NULL
        )
        """,

        // 6) listening_progress：听书设置 + 位置镜像
        """
        CREATE TABLE listening_progress (
            book_id TEXT PRIMARY KEY NOT NULL REFERENCES book (id) ON DELETE CASCADE,
            chapter_id TEXT NOT NULL,
            chapter_index INTEGER NOT NULL CHECK (chapter_index >= 0),
            paragraph_index INTEGER NOT NULL CHECK (paragraph_index >= 0),
            char_offset INTEGER NOT NULL CHECK (char_offset >= 0),
            rate REAL NOT NULL DEFAULT 1.0 CHECK (rate >= 0.5 AND rate <= 2.0),
            voice_id TEXT,
            auto_next INTEGER NOT NULL DEFAULT 1 CHECK (auto_next IN (0, 1)),
            timer_minutes INTEGER CHECK (timer_minutes IS NULL OR timer_minutes IN (15, 30, 60)),
            last_played_at REAL,
            updated_at REAL NOT NULL
        )
        """,

        // 7) reading_history：最近阅读（每书一行）
        """
        CREATE TABLE reading_history (
            id TEXT PRIMARY KEY NOT NULL,
            book_id TEXT NOT NULL UNIQUE REFERENCES book (id) ON DELETE CASCADE,
            chapter_id TEXT NOT NULL,
            chapter_index INTEGER NOT NULL CHECK (chapter_index >= 0),
            chapter_title TEXT NOT NULL,
            read_at REAL NOT NULL
        )
        """,
        """
        CREATE INDEX idx_reading_history_read_at ON reading_history (read_at DESC)
        """,
    ]
}
