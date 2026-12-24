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

    public init(
        dailyTokens: [String: Int64] = [:],
        models: [String: AGYModelAccumulator] = [:],
        inputTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        longestTurnSec: Int = 0
    ) {
        self.dailyTokens = dailyTokens
        self.models = models
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.longestTurnSec = longestTurnSec
    }

    public var totalTokens: Int64 {
        inputTokens + cacheReadTokens + outputTokens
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

    public init(
        splitDailyTokens: [String: Int64] = [:],
        inputTokens: Int64 = 0,
        cachedInputTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        totalTokens: Int64 = 0
    ) {
        self.splitDailyTokens = splitDailyTokens
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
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
            self.db = handle
            Self.configureAndCreateTables(db: handle)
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

    private static func configureAndCreateTables(db: OpaquePointer?) {
        guard let db else { return }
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
            models_json TEXT NOT NULL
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
            split_daily_json TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS provider_snapshot_cache (
            source TEXT PRIMARY KEY,
            payload_json TEXT NOT NULL,
            fetched_at REAL NOT NULL
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    public func loadAGYFileEntries() -> [String: AGYCacheEntry] {
        guard let db else { return [:] }
        var result: [String: AGYCacheEntry] = [:]
        let sql = """
        SELECT conv_id, path, mtime_ms, file_size, longest_turn_sec,
               input_tokens, cache_read_tokens, output_tokens, daily_json, models_json
        FROM agy_file_cache;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let convID = readText(stmt, column: 0),
                  let path = readText(stmt, column: 1),
                  let dailyJSON = readText(stmt, column: 8),
                  let modelsJSON = readText(stmt, column: 9)
            else {
                continue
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
                    longestTurnSec: longestTurnSec
                )
            )
        }
        return result
    }

    public func upsertAGYFileEntries(_ entries: [AGYCacheEntry]) {
        guard let db, !entries.isEmpty else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)

        let sql = """
        INSERT INTO agy_file_cache (
            conv_id, path, mtime_ms, file_size, longest_turn_sec,
            input_tokens, cache_read_tokens, output_tokens, daily_json, models_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(conv_id) DO UPDATE SET
            path = excluded.path,
            mtime_ms = excluded.mtime_ms,
            file_size = excluded.file_size,
            longest_turn_sec = excluded.longest_turn_sec,
            input_tokens = excluded.input_tokens,
            cache_read_tokens = excluded.cache_read_tokens,
            output_tokens = excluded.output_tokens,
            daily_json = excluded.daily_json,
            models_json = excluded.models_json;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }

        for entry in entries {
            guard let dailyData = try? encoder.encode(entry.summary.dailyTokens),
                  let dailyJSON = String(data: dailyData, encoding: .utf8),
                  let modelsData = try? encoder.encode(entry.summary.models),
                  let modelsJSON = String(data: modelsData, encoding: .utf8)
            else {
                continue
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
            sqlite3_step(stmt)
        }

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func pruneAGYEntries(keeping activeIDs: Set<String>) {
        guard let db else { return }
        let existing = Array(loadAGYFileEntries().keys)
        let staleIDs = existing.filter { !activeIDs.contains($0) }
        guard !staleIDs.isEmpty else { return }

        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        let sql = "DELETE FROM agy_file_cache WHERE conv_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }

        for id in staleIDs {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func loadCodexFileEntries() -> [String: CodexCacheEntry] {
        guard let db else { return [:] }
        var result: [String: CodexCacheEntry] = [:]
        let sql = """
        SELECT file_key, path, mtime_ms, file_size, tz_id,
               input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json
        FROM codex_file_cache;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let fileKey = readText(stmt, column: 0),
                  let path = readText(stmt, column: 1),
                  let tzID = readText(stmt, column: 4),
                  let splitDailyJSON = readText(stmt, column: 9)
            else {
                continue
            }
            let mtimeMs = sqlite3_column_int64(stmt, 2)
            let fileSize = sqlite3_column_int64(stmt, 3)
            let inputTokens = sqlite3_column_int64(stmt, 5)
            let cachedInputTokens = sqlite3_column_int64(stmt, 6)
            let outputTokens = sqlite3_column_int64(stmt, 7)
            let totalTokens = sqlite3_column_int64(stmt, 8)
            let splitDaily = (try? decoder.decode([String: Int64].self, from: Data(splitDailyJSON.utf8))) ?? [:]

            result[fileKey] = CodexCacheEntry(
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
                    totalTokens: totalTokens
                )
            )
        }
        return result
    }

    public func upsertCodexFileEntries(_ entries: [CodexCacheEntry]) {
        guard let db, !entries.isEmpty else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)

        let sql = """
        INSERT INTO codex_file_cache (
            file_key, path, mtime_ms, file_size, tz_id,
            input_tokens, cached_input_tokens, output_tokens, total_tokens, split_daily_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(file_key) DO UPDATE SET
            path = excluded.path,
            mtime_ms = excluded.mtime_ms,
            file_size = excluded.file_size,
            tz_id = excluded.tz_id,
            input_tokens = excluded.input_tokens,
            cached_input_tokens = excluded.cached_input_tokens,
            output_tokens = excluded.output_tokens,
            total_tokens = excluded.total_tokens,
            split_daily_json = excluded.split_daily_json;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }

        for entry in entries {
            guard let splitData = try? encoder.encode(entry.summary.splitDailyTokens),
                  let splitJSON = String(data: splitData, encoding: .utf8)
            else {
                continue
            }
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
            sqlite3_step(stmt)
        }

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    public func pruneCodexEntries(keeping activeKeys: Set<String>) {
        guard let db else { return }
        let existing = Array(loadCodexFileEntries().keys)
        let staleKeys = existing.filter { !activeKeys.contains($0) }
        guard !staleKeys.isEmpty else { return }

        sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil)
        let sql = "DELETE FROM codex_file_cache WHERE file_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return
        }
        defer { sqlite3_finalize(stmt) }

        for key in staleKeys {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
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

    public func saveSnapshot(_ snapshot: ProviderSnapshot) {
        saveSnapshot(snapshot, forKey: snapshot.source.rawValue)
    }

    public func saveSnapshot(_ snapshot: ProviderSnapshot, forKey key: String) {
        guard let db,
              let data = try? encoder.encode(snapshot),
              let json = String(data: data, encoding: .utf8)
        else {
            return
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
            return
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, json, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, snapshot.fetchedAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    private func readText(_ stmt: OpaquePointer, column: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: ptr)
    }
}
