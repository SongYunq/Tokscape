import Foundation
import XCTest
@testable import TokscapeCore

private struct AGYFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var database: URL { root.appendingPathComponent("usage.sqlite") }
    var brain: URL { root.appendingPathComponent("brain") }
    var log: URL { brain.appendingPathComponent("session/.system_generated/logs/transcript.jsonl") }
    var collector: AGYCollector {
        AGYCollector(brainRoots: [brain], timeZone: TimeZone(secondsFromGMT: 0)!)
    }

    init() throws {
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func write(_ rows: [String]) throws {
        try rows.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
    }

    func refresh() async -> ProviderSnapshot {
        // Reopen the database on every scan, including after truncation.
        await collector.collect(cache: UsageCacheStore(databaseURL: database))
    }
}

final class AGYUsageTests: XCTestCase {
    func testNewUsageAfterTruncationAndRestoreIsCountedOnce() async throws {
        let fixture = try AGYFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = #"{"step_index":1,"created_at":"2026-12-20T10:00:00Z","model":"test","input_tokens":170}"#
        let old = #"{"step_index":2,"created_at":"2026-12-20T11:00:00Z","model":"test","output_tokens":330}"#
        let recent = #"{"step_index":2,"created_at":"2026-12-21T13:00:00Z","model":"test","cache_read_tokens":50}"#
        try fixture.write([first, old])
        let initial = await fixture.refresh()
        XCTAssertEqual(initial.lifetimeTokens, 500)
        try fixture.write([first])
        let truncated = await fixture.refresh()
        XCTAssertEqual(truncated.lifetimeTokens, 500)
        try fixture.write([first, recent])
        let updated = await fixture.refresh()
        XCTAssertEqual(updated.lifetimeTokens, 550)
        XCTAssertEqual(updated.dailyBuckets.map(\.tokens), [500, 50])
        XCTAssertEqual(updated.topModels.first?.steps, 3)
        XCTAssertEqual(updated.topModels.first?.tokens, 550)
        XCTAssertEqual(updated.outputTokens, 330)
        XCTAssertEqual(updated.cacheReadTokens, 50)
        try fixture.write([first, old, recent])
        let restored = await fixture.refresh()
        XCTAssertEqual(restored.lifetimeTokens, 550)
        XCTAssertEqual(restored.cumulativeBuckets.last?.tokens, 550)
        XCTAssertEqual(restored.totalThreads, 1)
    }

    func testStableIDsAndUnidentifiedOccurrencesSurviveReplay() async throws {
        let fixture = try AGYFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let event = #"{"event_id":"fixture-private-id","input_tokens":10,"content":"private body"}"#
        let replay = #"{"input_tokens":10,"event_id":"fixture-private-id"}"#
        let anonymous = #"{"input_tokens":20}"#
        try fixture.write([event, replay, anonymous, anonymous])
        let first = await fixture.refresh()
        XCTAssertEqual(first.lifetimeTokens, 50)
        try fixture.write([anonymous])
        _ = await fixture.refresh()
        try fixture.write([replay, anonymous, anonymous, anonymous])
        let latest = await fixture.refresh()
        XCTAssertEqual(latest.lifetimeTokens, 70)
        let cached = await UsageCacheStore(databaseURL: fixture.database).loadAGYFileEntries()
        let summary = try XCTUnwrap(cached["session"]?.summary)
        XCTAssertEqual(summary.eventCounts?.count, 2)
        let stored = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        XCTAssertFalse(stored.contains("fixture-private-id"))
        XCTAssertFalse(stored.contains("private body"))
    }

    func testMalformedAndOverflowingRecordsCannotContributePartialCounts() {
        let rows = [
            #"{"input_tokens":100,"output_tokens":1,"model":"unfinished"#,
            #"{"input_tokens":100,"ignored":[1,2}"#,
            #"{"input_tokens":100}not-json"#,
            #"{"input_tokens":100,"cache_read_tokens":-1}"#,
            #"{"input_tokens":100,"output_tokens":9223372036854775807}"#,
            #"{"input_tokens":100,"output_tokens":9223372036854775808}"#,
            #"{"input_tokens":9007199254740991,"output_tokens":1}"#,
            #"{"type":"PLANNER_RESPONSE","model":{},"content":{"input_tokens":400},"input_tokens":7}"#
        ]
        let result = AGYTranscriptFastScanner.scan(
            data: Data(rows.joined(separator: "\n").utf8),
            timeZone: TimeZone(secondsFromGMT: 0)!,
            fallbackTimestamp: 0
        )
        XCTAssertEqual(result.totalTokens, 7)
        XCTAssertEqual(result.eventCounts?.count, 1)
        XCTAssertEqual(result.dailyTokens, ["1970-01-01": 7])
    }

    func testLegacySummarySeedsIdentitiesBeforeCacheCanBeReused() async throws {
        let fixture = try AGYFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = #"{"created_at":"2026-12-20T10:00:00Z","input_tokens":170}"#
        let old = #"{"created_at":"2026-12-20T11:00:00Z","input_tokens":330}"#
        try fixture.write([first])
        let values = try fixture.log.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let legacy = AGYCacheEntry(
            convID: "session", path: fixture.log.path,
            mtimeMs: Int64(try XCTUnwrap(values.contentModificationDate).timeIntervalSince1970 * 1000),
            fileSize: Int64(try XCTUnwrap(values.fileSize)),
            summary: AGYFileSummary(dailyTokens: ["2026-12-20": 500], inputTokens: 500)
        )
        let cache = UsageCacheStore(databaseURL: fixture.database)
        await cache.upsertAGYFileEntries([legacy])
        let baseline = await fixture.refresh()
        XCTAssertEqual(baseline.lifetimeTokens, 500)
        let entries = await cache.loadAGYFileEntries()
        XCTAssertEqual(entries["session"]?.summary.eventCounts?.count, 1)
        try fixture.write([first, old])
        let restored = await fixture.refresh()
        XCTAssertEqual(restored.lifetimeTokens, 500)
        let restoredEntries = await cache.loadAGYFileEntries()
        XCTAssertEqual(restoredEntries["session"]?.summary.eventCounts?.count, 2)
    }

    func testWriteFailureWarnsWithoutDiscardingCurrentUsage() async throws {
        let fixture = try AGYFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try fixture.write([#"{"input_tokens":30}"#])
        let cache = UsageCacheStore(databaseURL: fixture.log.appendingPathComponent("unwritable.sqlite"))
        let report = await fixture.collector.collect(cache: cache)
        XCTAssertEqual(report.lifetimeTokens, 30)
        XCTAssertTrue(report.isStaleCache)
        XCTAssertTrue(report.statusNote?.contains("写入失败") == true)
    }
}
