import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct AGYModelAccumulator: Codable, Sendable, Equatable {
    public var tokens: Int64
    public var inputTokens: Int64
    public var cacheReadTokens: Int64
    public var outputTokens: Int64
    public var steps: Int

    public init(
        tokens: Int64 = 0,
        inputTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        steps: Int = 0
    ) {
        self.tokens = tokens
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.steps = steps
    }
}

public struct AGYFileSummary: Codable, Sendable, Equatable {
    public var dailyTokens: [String: Int64]
    public var models: [String: AGYModelAccumulator]
    public var inputTokens: Int64
    public var cacheReadTokens: Int64
    public var outputTokens: Int64
    public var longestTurnSec: Int
    public var eventCounts: [String: Int]?
    public var untrackedTokens: Int64?

    public init(
        dailyTokens: [String: Int64] = [:],
        models: [String: AGYModelAccumulator] = [:],
        inputTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        longestTurnSec: Int = 0,
        eventCounts: [String: Int]? = nil,
        untrackedTokens: Int64? = nil
    ) {
        self.dailyTokens = dailyTokens
        self.models = models
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.longestTurnSec = longestTurnSec
        self.eventCounts = eventCounts
        self.untrackedTokens = untrackedTokens
    }

    public var totalTokens: Int64 {
        UsageMath.add(UsageMath.add(inputTokens, cacheReadTokens), outputTokens)
    }
}

public struct AGYCacheEntry: Sendable, Equatable {
    public var convID: String
    public var path: String
    public var mtimeMs: Int64
    public var fileSize: Int64
    public var summary: AGYFileSummary

    public init(convID: String, path: String, mtimeMs: Int64, fileSize: Int64, summary: AGYFileSummary) {
        self.convID = convID
        self.path = path
        self.mtimeMs = mtimeMs
        self.fileSize = fileSize
        self.summary = summary
    }
}

public struct CodexFileSummary: Codable, Sendable, Equatable {
    /// Key format: "YYYY-MM-DD|YYYY-MM-DD" representing "utcDay|localDay".
    public var splitDailyTokens: [String: Int64]
    public var inputTokens: Int64
    public var cachedInputTokens: Int64
    public var outputTokens: Int64
    public var totalTokens: Int64
    public var modelProvider: String
    var events: [CodexUsageEvent]?

    public var isThirdPartyProvider: Bool {
        let normalized = modelProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized != "openai"
    }

    public init(
        splitDailyTokens: [String: Int64] = [:],
        inputTokens: Int64 = 0,
        cachedInputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        totalTokens: Int64 = 0,
        modelProvider: String = "openai"
    ) {
        self.splitDailyTokens = splitDailyTokens
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.modelProvider = modelProvider
    }
}

public struct CodexCacheEntry: Sendable, Equatable {
    public var fileKey: String
    public var path: String
    public var mtimeMs: Int64
    public var fileSize: Int64
    public var timeZoneID: String
    public var summary: CodexFileSummary

    public init(
        fileKey: String,
        path: String,
        mtimeMs: Int64,
        fileSize: Int64,
        timeZoneID: String,
        summary: CodexFileSummary
    ) {
        self.fileKey = fileKey
        self.path = path
        self.mtimeMs = mtimeMs
        self.fileSize = fileSize
        self.timeZoneID = timeZoneID
        self.summary = summary
    }
}

public struct ChatGPTDailyLedgerRow: Sendable, Equatable {
    public var date: String
    public var remoteTokens: Int64
    public var localTokens: Int64
    public var thirdPartyTokens: Int64

    /// Sum of per-account maxima, before adding independent API calls.
    var reconciledTokens: Int64 = 0
    /// Pre-index history that has no remaining supporting file summaries.
    var legacyFloor: Int64 = 0

    public var effectiveTokens: Int64 {
        max(legacyFloor, UsageMath.add(max(remoteTokens, localTokens, reconciledTokens), thirdPartyTokens))
    }

    public init(
        date: String,
        remoteTokens: Int64 = 0,
        localTokens: Int64 = 0,
        thirdPartyTokens: Int64 = 0
    ) {
        self.date = date
        self.remoteTokens = remoteTokens
        self.localTokens = localTokens
        self.thirdPartyTokens = thirdPartyTokens
    }
}

public struct ChatGPTLedgerMeta: Sendable, Equatable {
    public var longestRunningTurnSec: Int
    public var totalThreads: Int
    public var lastRemoteSyncAt: Date?
    public var lastStatsAsOf: String?

    public init(
        longestRunningTurnSec: Int = 0,
        totalThreads: Int = 0,
        lastRemoteSyncAt: Date? = nil,
        lastStatsAsOf: String? = nil
    ) {
        self.longestRunningTurnSec = longestRunningTurnSec
        self.totalThreads = totalThreads
        self.lastRemoteSyncAt = lastRemoteSyncAt
        self.lastStatsAsOf = lastStatsAsOf
    }

    public static let empty = ChatGPTLedgerMeta()
}

public actor UsageCacheStore {
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("Tokscape", isDirectory: true)
            .appendingPathComponent("cache.sqlite", isDirectory: false)
    }

    public init(databaseURL: URL = UsageCacheStore.defaultDatabaseURL()) {
        let directory = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        if sqlite3_open_v2(
            databaseURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK {
            if Self.configureAndCreateTables(db: handle) {
                self.db = handle
            } else {
                sqlite3_close(handle)
                self.db = nil
            }
        } else {
            if let handle {
                sqlite3_close(handle)
            }
            self.db = nil
        }
    }

    isolated deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func configureAndCreateTables(db: OpaquePointer?) -> Bool {
        guard let db else { return false }
        sqlite3_busy_timeout(db, 250)
        let sql = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS agy_file_cache (
            conv_id TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            mtime_ms INTEGER NOT NULL,
            file_size INTEGER NOT NULL,
            longest_turn_sec INTEGER NOT NULL,
            input_tokens INTEGER NOT NULL,
            cache_read_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            daily_json TEXT NOT NULL,
            models_json TEXT NOT NULL,
            event_counts TEXT,
            untracked_tokens INTEGER
        );
        CREATE TABLE IF NOT EXISTS codex_file_cache (
            file_key TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            mtime_ms INTEGER NOT NULL,
            file_size INTEGER NOT NULL,
            tz_id TEXT NOT NULL,
            input_tokens INTEGER NOT NULL,
            cached_input_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            total_tokens INTEGER NOT NULL,
            split_daily_json TEXT NOT NULL,
            model_provider TEXT NOT NULL DEFAULT 'openai',
            events_json TEXT
        );
        CREATE TABLE IF NOT EXISTS provider_snapshot_cache (
            source TEXT PRIMARY KEY,
            payload_json TEXT NOT NULL,
            fetched_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS chatgpt_daily_ledger (
            date TEXT PRIMARY KEY,
            remote_tokens INTEGER NOT NULL DEFAULT 0,
            local_tokens INTEGER NOT NULL DEFAULT 0,
            third_party_tokens INTEGER NOT NULL DEFAULT 0,
            reconciled_tokens INTEGER NOT NULL DEFAULT 0,
            legacy_floor INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS chatgpt_accounts (
            account_key TEXT PRIMARY KEY,
            usage_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS chatgpt_ledger_meta (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            longest_running_turn_sec INTEGER NOT NULL DEFAULT 0,
            total_threads INTEGER NOT NULL DEFAULT 0,
            last_remote_sync_at REAL NOT NULL DEFAULT 0,
            last_stats_as_of TEXT
        );
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { return false }
        let columns = [
            ("codex_file_cache", "model_provider", "TEXT NOT NULL DEFAULT 'openai'"),
            ("codex_file_cache", "events_json", "TEXT"),
            ("agy_file_cache", "event_counts", "TEXT"),
            ("agy_file_cache", "untracked_tokens", "INTEGER"),
            ("chatgpt_daily_ledger", "third_party_tokens", "INTEGER NOT NULL DEFAULT 0"),
            ("chatgpt_daily_ledger", "reconciled_tokens", "INTEGER NOT NULL DEFAULT 0"),
            ("chatgpt_daily_ledger", "legacy_floor", "INTEGER NOT NULL DEFAULT 0")
        ]
        for (table, column, definition) in columns {
            if sqlite3_table_column_metadata(db, nil, table, column, nil, nil, nil, nil, nil) != SQLITE_OK {
                let alter = "ALTER TABLE \(table) ADD COLUMN \(column) \(definition);"
                guard sqlite3_exec(db, alter, nil, nil, nil) == SQLITE_OK else { return false }
            }
        }
        guard migrateCodexFileKeysIfNeeded(db: db) else { return false }
        // v4 retains old daily totals. A NULL event index forces a rescan of live files.
        // Previously deleted files continue to contribute their saved summaries.
        var version: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &version, nil) == SQLITE_OK else { return false }
        let current = sqlite3_step(version) == SQLITE_ROW ? sqlite3_column_int(version, 0) : nil
        sqlite3_finalize(version)
        guard let current else { return false }
        guard current < 4 else { return true }
        // Only orphaned daily totals need a separate floor. Where file histories survive,
        // recalculate the categories instead of locking in an earlier double count.
        let migration = """
        BEGIN IMMEDIATE;
        UPDATE chatgpt_daily_ledger
        SET legacy_floor = MAX(remote_tokens, local_tokens) + third_party_tokens
        WHERE (local_tokens > 0 OR third_party_tokens > 0) AND date NOT IN (
            SELECT DISTINCT substr(day.key, 1, 10) FROM codex_file_cache,
            json_each(CASE WHEN json_valid(split_daily_json) THEN split_daily_json ELSE '{}' END) AS day
            WHERE day.value > 0 AND day.key IS NOT NULL
        );
        PRAGMA user_version = 4;
        COMMIT;
        """
        guard sqlite3_exec(db, migration, nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return false
        }
        return true
    }

    private struct MigratedCodexRow {
        let canonicalKey: String
        let path: String
        let mtimeMs: Int64
        let fileSize: Int64
        let tzID: String
        let inputTokens: Int64
        let cachedInputTokens: Int64
        let outputTokens: Int64
        let totalTokens: Int64
        let splitDailyJSON: String
        let modelProvider: String
        let eventsJSON: String?
    }

    /// Migrates legacy full-path keys in `codex_file_cache` to canonical UUID/filename keys,
    /// deduplicating entries moved between `sessions/` and `archived_sessions/`.
    private static func migrateCodexFileKeysIfNeeded(db: OpaquePointer) -> Bool {
        var checkStmt: OpaquePointer?
        let checkSQL = "SELECT COUNT(*) FROM codex_file_cache WHERE instr(file_key, '/') > 0;"
        guard sqlite3_prepare_v2(db, checkSQL, -1, &checkStmt, nil) == SQLITE_OK, let checkStmt else {
            return false
        }
        let legacyCount: Int64
        if sqlite3_step(checkStmt) == SQLITE_ROW {
            legacyCount = sqlite3_column_int64(checkStmt, 0)
        } else {
            sqlite3_finalize(checkStmt)
            return false
        }
        sqlite3_finalize(checkStmt)
        guard legacyCount > 0 else { return true }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }

        let selectSQL = """
        SELECT file_key, path, mtime_ms, file_size, tz_id,
               input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json,
               model_provider, events_json
        FROM codex_file_cache;
        """
        var selectStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, selectSQL, -1, &selectStmt, nil) == SQLITE_OK, let selectStmt else {
            return false
        }

        var deduplicated: [String: MigratedCodexRow] = [:]
        var stepResult = sqlite3_step(selectStmt)
        while stepResult == SQLITE_ROW {
            if let fileKey = readTextStatic(selectStmt, column: 0),
               let path = readTextStatic(selectStmt, column: 1),
               let tzID = readTextStatic(selectStmt, column: 4),
               let splitDailyJSON = readTextStatic(selectStmt, column: 9) {
                let modelProvider = readTextStatic(selectStmt, column: 10) ?? "openai"
                let candidate = MigratedCodexRow(
                    canonicalKey: CodexLocalCollector.canonicalFileKey(forPath: path.isEmpty ? fileKey : path),
                    path: path,
                    mtimeMs: sqlite3_column_int64(selectStmt, 2),
                    fileSize: sqlite3_column_int64(selectStmt, 3),
                    tzID: tzID,
                    inputTokens: sqlite3_column_int64(selectStmt, 5),
                    cachedInputTokens: sqlite3_column_int64(selectStmt, 6),
                    outputTokens: sqlite3_column_int64(selectStmt, 7),
                    totalTokens: sqlite3_column_int64(selectStmt, 8),
                    splitDailyJSON: splitDailyJSON,
                    modelProvider: modelProvider.isEmpty ? "openai" : modelProvider,
                    eventsJSON: readTextStatic(selectStmt, column: 11)
                )
                if let existing = deduplicated[candidate.canonicalKey] {
                    let shouldReplace = candidate.totalTokens > existing.totalTokens ||
                        (candidate.totalTokens == existing.totalTokens && candidate.fileSize > existing.fileSize) ||
                        (candidate.totalTokens == existing.totalTokens && candidate.fileSize == existing.fileSize && candidate.mtimeMs > existing.mtimeMs)
                    if shouldReplace {
                        deduplicated[candidate.canonicalKey] = candidate
                    }
                } else {
                    deduplicated[candidate.canonicalKey] = candidate
                }
            } else {
                sqlite3_finalize(selectStmt)
                return false
            }
            stepResult = sqlite3_step(selectStmt)
        }
        sqlite3_finalize(selectStmt)

        guard stepResult == SQLITE_DONE else {
            return false
        }

        guard sqlite3_exec(db, "DELETE FROM codex_file_cache;", nil, nil, nil) == SQLITE_OK else {
            return false
        }

        let insertSQL = """
        INSERT INTO codex_file_cache (
            file_key, path, mtime_ms, file_size, tz_id,
            input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json,
            model_provider, events_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var insertStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStmt, nil) == SQLITE_OK, let insertStmt else {
            return false
        }
        defer { sqlite3_finalize(insertStmt) }

        for row in deduplicated.values {
            sqlite3_reset(insertStmt)
            sqlite3_clear_bindings(insertStmt)
            sqlite3_bind_text(insertStmt, 1, row.canonicalKey, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insertStmt, 2, row.path, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(insertStmt, 3, row.mtimeMs)
            sqlite3_bind_int64(insertStmt, 4, row.fileSize)
            sqlite3_bind_text(insertStmt, 5, row.tzID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(insertStmt, 6, row.inputTokens)
            sqlite3_bind_int64(insertStmt, 7, row.cachedInputTokens)
            sqlite3_bind_int64(insertStmt, 8, row.outputTokens)
            sqlite3_bind_int64(insertStmt, 9, row.totalTokens)
            sqlite3_bind_text(insertStmt, 10, row.splitDailyJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insertStmt, 11, row.modelProvider, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(insertStmt, 12, row.eventsJSON, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(insertStmt) == SQLITE_DONE else {
                return false
            }
        }

        return sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
    }

    public func loadAGYFileEntries() -> [String: AGYCacheEntry] {
        checkedAGYFileEntries() ?? [:]
    }

    func checkedAGYFileEntries() -> [String: AGYCacheEntry]? {
        guard let db else { return nil }
        var result: [String: AGYCacheEntry] = [:]
        let sql = """
        SELECT conv_id, path, mtime_ms, file_size, longest_turn_sec,
               input_tokens, cache_read_tokens, output_tokens, daily_json, models_json, event_counts, untracked_tokens
        FROM agy_file_cache;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let convID = readText(stmt, column: 0),
                  let path = readText(stmt, column: 1),
                  let dailyJSON = readText(stmt, column: 8),
                  let modelsJSON = readText(stmt, column: 9)
            else {
                return nil
            }
            let mtimeMs = sqlite3_column_int64(stmt, 2)
            let fileSize = sqlite3_column_int64(stmt, 3)
            let longestTurnSec = Int(sqlite3_column_int64(stmt, 4))
            let inputTokens = sqlite3_column_int64(stmt, 5)
            let cacheReadTokens = sqlite3_column_int64(stmt, 6)
            let outputTokens = sqlite3_column_int64(stmt, 7)

            let daily = (try? decoder.decode([String: Int64].self, from: Data(dailyJSON.utf8))) ?? [:]
            let models = (try? decoder.decode([String: AGYModelAccumulator].self, from: Data(modelsJSON.utf8))) ?? [:]

            result[convID] = AGYCacheEntry(
                convID: convID,
                path: path,
                mtimeMs: mtimeMs,
                fileSize: fileSize,
                summary: AGYFileSummary(
                    dailyTokens: daily,
                    models: models,
                    inputTokens: inputTokens,
                    cacheReadTokens: cacheReadTokens,
                    outputTokens: outputTokens,
                    longestTurnSec: longestTurnSec,
                    eventCounts: readText(stmt, column: 10).flatMap {
                        try? decoder.decode([String: Int].self, from: Data($0.utf8))
                    },
                    untrackedTokens: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 11)
                )
            )
            step = sqlite3_step(stmt)
        }
        return step == SQLITE_DONE ? result : nil
    }

    @discardableResult
    public func upsertAGYFileEntries(_ entries: [AGYCacheEntry]) -> Bool {
        guard !entries.isEmpty else { return true }
        guard let db, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }

        let sql = """
        INSERT INTO agy_file_cache (
            conv_id, path, mtime_ms, file_size, longest_turn_sec,
            input_tokens, cache_read_tokens, output_tokens, daily_json, models_json, event_counts, untracked_tokens
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(conv_id) DO UPDATE SET
            path = excluded.path,
            mtime_ms = excluded.mtime_ms,
            file_size = excluded.file_size,
            longest_turn_sec = excluded.longest_turn_sec,
            input_tokens = excluded.input_tokens,
            cache_read_tokens = excluded.cache_read_tokens,
            output_tokens = excluded.output_tokens,
            daily_json = excluded.daily_json,
            models_json = excluded.models_json,
            event_counts = excluded.event_counts,
            untracked_tokens = excluded.untracked_tokens;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        for entry in entries {
            guard let dailyData = try? encoder.encode(entry.summary.dailyTokens),
                  let dailyJSON = String(data: dailyData, encoding: .utf8),
                  let modelsData = try? encoder.encode(entry.summary.models),
                  let modelsJSON = String(data: modelsData, encoding: .utf8)
            else {
                return false
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, entry.convID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, entry.path, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 3, entry.mtimeMs)
            sqlite3_bind_int64(stmt, 4, entry.fileSize)
            sqlite3_bind_int64(stmt, 5, Int64(entry.summary.longestTurnSec))
            sqlite3_bind_int64(stmt, 6, entry.summary.inputTokens)
            sqlite3_bind_int64(stmt, 7, entry.summary.cacheReadTokens)
            sqlite3_bind_int64(stmt, 8, entry.summary.outputTokens)
            sqlite3_bind_text(stmt, 9, dailyJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 10, modelsJSON, -1, SQLITE_TRANSIENT)
            if let counts = entry.summary.eventCounts {
                guard let data = try? encoder.encode(counts) else { return false }
                sqlite3_bind_text(stmt, 11, String(decoding: data, as: UTF8.self), -1, SQLITE_TRANSIENT)
            }
            if let amount = entry.summary.untrackedTokens {
                sqlite3_bind_int64(stmt, 12, amount)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        }

        return sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
    }

    public func loadCodexFileEntries() -> [String: CodexCacheEntry] {
        checkedCodexFileEntries() ?? [:]
    }

    func checkedCodexFileEntries() -> [String: CodexCacheEntry]? {
        guard let db else { return nil }
        var result: [String: CodexCacheEntry] = [:]
        let sql = """
        SELECT file_key, path, mtime_ms, file_size, tz_id,
               input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json,
               model_provider, events_json
        FROM codex_file_cache;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let fileKey = readText(stmt, column: 0),
                  let path = readText(stmt, column: 1),
                  let tzID = readText(stmt, column: 4),
                  let splitDailyJSON = readText(stmt, column: 9)
            else {
                return nil
            }
            let mtimeMs = sqlite3_column_int64(stmt, 2)
            let fileSize = sqlite3_column_int64(stmt, 3)
            let inputTokens = sqlite3_column_int64(stmt, 5)
            let cachedInputTokens = sqlite3_column_int64(stmt, 6)
            let outputTokens = sqlite3_column_int64(stmt, 7)
            let totalTokens = sqlite3_column_int64(stmt, 8)
            let splitDaily = (try? decoder.decode([String: Int64].self, from: Data(splitDailyJSON.utf8))) ?? [:]
            let modelProvider = readText(stmt, column: 10) ?? "openai"

            var record = CodexCacheEntry(
                fileKey: fileKey,
                path: path,
                mtimeMs: mtimeMs,
                fileSize: fileSize,
                timeZoneID: tzID,
                summary: CodexFileSummary(
                    splitDailyTokens: splitDaily,
                    inputTokens: inputTokens,
                    cachedInputTokens: cachedInputTokens,
                    outputTokens: outputTokens,
                    totalTokens: totalTokens,
                    modelProvider: modelProvider.isEmpty ? "openai" : modelProvider
                )
            )
            if let rawEvents = readText(stmt, column: 11) {
                record.summary.events = try? decoder.decode([CodexUsageEvent].self, from: Data(rawEvents.utf8))
            }
            result[fileKey] = record
            step = sqlite3_step(stmt)
        }
        return step == SQLITE_DONE ? result : nil
    }

    @discardableResult
    public func upsertCodexFileEntries(_ entries: [CodexCacheEntry]) -> Bool {
        guard !entries.isEmpty else { return true }
        guard let db, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }

        let sql = """
        INSERT INTO codex_file_cache (
            file_key, path, mtime_ms, file_size, tz_id,
            input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json,
            model_provider, events_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_key) DO UPDATE SET
            path = excluded.path,
            mtime_ms = excluded.mtime_ms,
            file_size = excluded.file_size,
            tz_id = excluded.tz_id,
            input_tokens = excluded.input_tokens,
            cached_input_tokens = excluded.cached_input_tokens,
            output_tokens = excluded.output_tokens,
            total_tokens = excluded.total_tokens,
            split_daily_json = excluded.split_daily_json,
            model_provider = excluded.model_provider,
            events_json = excluded.events_json;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        for entry in entries {
            guard let splitData = try? encoder.encode(entry.summary.splitDailyTokens),
                  let splitJSON = String(data: splitData, encoding: .utf8)
            else {
                return false
            }
            let normalizedProvider = entry.summary.modelProvider.isEmpty ? "openai" : entry.summary.modelProvider.lowercased()
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, entry.fileKey, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, entry.path, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 3, entry.mtimeMs)
            sqlite3_bind_int64(stmt, 4, entry.fileSize)
            sqlite3_bind_text(stmt, 5, entry.timeZoneID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 6, entry.summary.inputTokens)
            sqlite3_bind_int64(stmt, 7, entry.summary.cachedInputTokens)
            sqlite3_bind_int64(stmt, 8, entry.summary.outputTokens)
            sqlite3_bind_int64(stmt, 9, entry.summary.totalTokens)
            sqlite3_bind_text(stmt, 10, splitJSON, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 11, normalizedProvider, -1, SQLITE_TRANSIENT)
            if let events = entry.summary.events {
                guard let data = try? encoder.encode(events) else { return false }
                sqlite3_bind_text(stmt, 12, String(decoding: data, as: UTF8.self), -1, SQLITE_TRANSIENT)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        }

        return sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
    }

    public func loadChatGPTDailyLedger() -> [String: ChatGPTDailyLedgerRow] {
        readLedger() ?? [:]
    }

    private func readLedger() -> [String: ChatGPTDailyLedgerRow]? {
        guard let db else { return nil }
        let sql = "SELECT date, remote_tokens, local_tokens, third_party_tokens, reconciled_tokens, legacy_floor FROM chatgpt_daily_ledger;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        var result: [String: ChatGPTDailyLedgerRow] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let date = readText(stmt, column: 0) else { return nil }
            var row = ChatGPTDailyLedgerRow(
                date: date, remoteTokens: max(0, sqlite3_column_int64(stmt, 1)),
                localTokens: max(0, sqlite3_column_int64(stmt, 2)),
                thirdPartyTokens: max(0, sqlite3_column_int64(stmt, 3))
            )
            row.reconciledTokens = max(0, sqlite3_column_int64(stmt, 4))
            row.legacyFloor = max(0, sqlite3_column_int64(stmt, 5))
            result[date] = row
            step = sqlite3_step(stmt)
        }
        return step == SQLITE_DONE ? result : nil
    }

    private func writeLedger(_ rows: [String: ChatGPTDailyLedgerRow], replacing old: [String: ChatGPTDailyLedgerRow]) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT INTO chatgpt_daily_ledger (date, remote_tokens, local_tokens, third_party_tokens, reconciled_tokens)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(date) DO UPDATE SET remote_tokens = excluded.remote_tokens,
            local_tokens = excluded.local_tokens, third_party_tokens = excluded.third_party_tokens,
            reconciled_tokens = excluded.reconciled_tokens;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        for (day, row) in rows where row != old[day] {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, day, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, row.remoteTokens)
            sqlite3_bind_int64(stmt, 3, row.localTokens)
            sqlite3_bind_int64(stmt, 4, row.thirdPartyTokens)
            sqlite3_bind_int64(stmt, 5, row.reconciledTokens)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        }
        return true
    }

    /// For callers that only have historical totals without account or request identities.
    public func mergeChatGPTDailyLedger(
        remoteDaily: [String: Int64],
        localDailyUTC: [String: Int64],
        thirdPartyDailyUTC: [String: Int64] = [:]
    ) -> [String: ChatGPTDailyLedgerRow] {
        guard let db, sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            return loadChatGPTDailyLedger()
        }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }
        guard let old = readLedger() else { return [:] }
        var ledger = old
        for day in Set(remoteDaily.keys).union(localDailyUTC.keys).union(thirdPartyDailyUTC.keys) {
            var row = ledger[day] ?? ChatGPTDailyLedgerRow(date: day)
            row.remoteTokens = max(row.remoteTokens, remoteDaily[day] ?? 0)
            row.localTokens = max(row.localTokens, localDailyUTC[day] ?? 0)
            row.thirdPartyTokens = max(row.thirdPartyTokens, thirdPartyDailyUTC[day] ?? 0)
            if row.effectiveTokens > 0 { ledger[day] = row }
        }
        guard writeLedger(ledger, replacing: old), sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            return old
        }
        return ledger
    }

    private func readAccounts() -> [String: AccountUsage]? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT account_key, usage_json FROM chatgpt_accounts;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        var result: [String: AccountUsage] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let key = readText(stmt, column: 0), let raw = readText(stmt, column: 1),
                  let account = try? decoder.decode(AccountUsage.self, from: Data(raw.utf8)) else { return nil }
            result[key] = account
            step = sqlite3_step(stmt)
        }
        return step == SQLITE_DONE ? result : nil
    }

    func lastSync(forAccount key: String) -> Date? {
        readAccounts()?[key]?.syncedAt
    }

    private func writeAccount(_ account: AccountUsage, key: String) -> Bool {
        guard let db, let data = try? encoder.encode(account) else { return false }
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO chatgpt_accounts (account_key, usage_json) VALUES (?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, String(decoding: data, as: UTF8.self), -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Only a committed refresh may advance an account's throttle or replace the dashboard.
    func reconcileUsage(
        local: CodexLocalSummary, accountKey: String?, remote: ProviderSnapshot?,
        staleReason: String?, now: Date, timeZone: TimeZone
    ) -> ProviderSnapshot? {
        guard !local.cacheFailed, let db,
              sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }
        guard var accounts = readAccounts(), let old = readLedger(), var meta = readMeta() else { return nil }
        var previous = old
        if old.isEmpty, accounts.isEmpty, let legacy = loadSnapshot(forKey: ChatGPTCollector.remoteCacheKey) {
            for bucket in legacy.dailyBuckets where bucket.tokens > 0 {
                previous[bucket.date] = ChatGPTDailyLedgerRow(date: bucket.date, remoteTokens: bucket.tokens)
            }
            meta.totalThreads = max(meta.totalThreads, legacy.totalThreads)
            meta.longestRunningTurnSec = max(meta.longestRunningTurnSec, legacy.longestRunningTurnSec)
            if !legacy.isStaleCache { meta.lastRemoteSyncAt = legacy.fetchedAt }
            meta.lastStatsAsOf = legacy.statsAsOf
        }
        if let remote, let key = accountKey {
            var account = accounts[key] ?? AccountUsage()
            account.merge(remote)
            guard writeAccount(account, key: key) else { return nil }
            accounts[key] = account
        }
        let result = UsageReconciliation(previous: previous, meta: meta, accounts: accounts, local: local, remote: remote)
        let snapshot = ChatGPTCollector.buildSnapshotFromLedger(
            ledger: result.ledger, meta: result.meta, local: local, staleReason: staleReason, now: now, timeZone: timeZone
        )
        guard writeLedger(result.ledger, replacing: old), writeMeta(result.meta), saveSnapshot(snapshot),
              sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else { return nil }
        return snapshot
    }

    public func loadChatGPTLedgerMeta() -> ChatGPTLedgerMeta {
        readMeta() ?? .empty
    }

    private func readMeta() -> ChatGPTLedgerMeta? {
        guard let db else { return nil }
        let sql = """
        SELECT longest_running_turn_sec, total_threads, last_remote_sync_at, last_stats_as_of
        FROM chatgpt_ledger_meta
        WHERE id = 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let step = sqlite3_step(stmt)
        if step == SQLITE_DONE { return .empty }
        guard step == SQLITE_ROW else { return nil }
        let longestTurn = Int(sqlite3_column_int64(stmt, 0))
        let totalThreads = Int(sqlite3_column_int64(stmt, 1))
        let syncTimestamp = sqlite3_column_double(stmt, 2)
        let lastStatsAsOf = readText(stmt, column: 3)

        return ChatGPTLedgerMeta(
            longestRunningTurnSec: longestTurn,
            totalThreads: totalThreads,
            lastRemoteSyncAt: syncTimestamp > 0 ? Date(timeIntervalSince1970: syncTimestamp) : nil,
            lastStatsAsOf: lastStatsAsOf
        )
    }

    public func mergeChatGPTLedgerMeta(
        longestRunningTurnSec: Int,
        totalThreads: Int,
        remoteSyncedAt: Date?,
        statsAsOf: String?
    ) -> ChatGPTLedgerMeta {
        _ = writeMeta(ChatGPTLedgerMeta(
            longestRunningTurnSec: longestRunningTurnSec, totalThreads: totalThreads,
            lastRemoteSyncAt: remoteSyncedAt, lastStatsAsOf: statsAsOf
        ))
        return loadChatGPTLedgerMeta()
    }

    private func writeMeta(_ meta: ChatGPTLedgerMeta) -> Bool {
        guard let db else { return false }
        let sql = """
        INSERT INTO chatgpt_ledger_meta (
            id, longest_running_turn_sec, total_threads, last_remote_sync_at, last_stats_as_of
        ) VALUES (1, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            longest_running_turn_sec = MAX(chatgpt_ledger_meta.longest_running_turn_sec, excluded.longest_running_turn_sec),
            total_threads = MAX(chatgpt_ledger_meta.total_threads, excluded.total_threads),
            last_remote_sync_at = MAX(chatgpt_ledger_meta.last_remote_sync_at, excluded.last_remote_sync_at),
            last_stats_as_of = COALESCE(excluded.last_stats_as_of, chatgpt_ledger_meta.last_stats_as_of);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, Int64(max(0, meta.longestRunningTurnSec)))
        sqlite3_bind_int64(stmt, 2, Int64(max(0, meta.totalThreads)))
        sqlite3_bind_double(stmt, 3, meta.lastRemoteSyncAt?.timeIntervalSince1970 ?? 0)
        if let statsAsOf = meta.lastStatsAsOf, !statsAsOf.isEmpty {
            sqlite3_bind_text(stmt, 4, statsAsOf, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    public func loadSnapshot(for source: UsageSource) -> ProviderSnapshot? {
        loadSnapshot(forKey: source.rawValue)
    }

    public func loadSnapshot(forKey key: String) -> ProviderSnapshot? {
        guard let db else { return nil }
        let sql = "SELECT payload_json FROM provider_snapshot_cache WHERE source = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let json = readText(stmt, column: 0) else {
            return nil
        }
        return try? decoder.decode(ProviderSnapshot.self, from: Data(json.utf8))
    }

    @discardableResult
    public func saveSnapshot(_ snapshot: ProviderSnapshot) -> Bool {
        saveSnapshot(snapshot, forKey: snapshot.source.rawValue)
    }

    @discardableResult
    public func saveSnapshot(_ snapshot: ProviderSnapshot, forKey key: String) -> Bool {
        guard let db,
              let data = try? encoder.encode(snapshot),
              let json = String(data: data, encoding: .utf8)
        else {
            return false
        }
        let sql = """
        INSERT INTO provider_snapshot_cache (source, payload_json, fetched_at)
        VALUES (?, ?, ?)
        ON CONFLICT(source) DO UPDATE SET
            payload_json = excluded.payload_json,
            fetched_at = excluded.fetched_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, snapshot.fetchedAt.timeIntervalSince1970)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        Self.readTextStatic(stmt, column: column)
    }

    private static func readTextStatic(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: ptr)
    }
}
