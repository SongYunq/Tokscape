import Foundation
import XCTest
@testable import TokscapeCore

final class TokscapeCoreTests: XCTestCase {
    private let shanghaiTZ = TimeZone(identifier: "Asia/Shanghai")!

    func testCompactTokenAndDurationFormatting() {
        XCTAssertEqual(UsageFormatters.formatCompactTokens(2_857_814_734), "28.6亿")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(945_419_535), "9.5亿")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(1_000_000_000), "10亿")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(128_347_076), "1.3亿")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(15_400), "1.5万")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(8_420), "8,420")

        XCTAssertEqual(UsageFormatters.formatDuration(seconds: 6119), "1 小时 42 分")
        XCTAssertEqual(UsageFormatters.formatDuration(seconds: 8200), "2 小时 17 分")
        XCTAssertEqual(UsageFormatters.formatDuration(seconds: 3600), "1 小时")
        XCTAssertEqual(UsageFormatters.formatDuration(seconds: 300), "5 分")
        XCTAssertEqual(UsageFormatters.formatDuration(seconds: 42), "42 秒")
        XCTAssertEqual(UsageFormatters.formatStreak(32), "32 天")
    }

    func testAGYScannerTokenSumAndNestedQuoteSafety() {
        let jsonl = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-12-19T16:30:00Z","content":"hello {\\"input_tokens\\": 99999, \\"cache_read_tokens\\": 88888, \\"output_tokens\\": 77777}"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-19T16:31:00Z","model":"gemini-4-neon-xhigh","input_tokens":1000,"cache_read_tokens":2000,"output_tokens":300,"thinking":"nested \\"output_tokens\\": 55555"}
        {"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"2026-12-19T16:32:30Z","content":"tool output"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-19T16:33:00Z","model":"gemini-4-neon-xhigh","input_tokens":500,"cache_read_tokens":4000,"output_tokens":200}
        """

        let summary = AGYTranscriptFastScanner.scan(data: Data(jsonl.utf8), timeZone: shanghaiTZ)

        XCTAssertEqual(summary.inputTokens, 1500)
        XCTAssertEqual(summary.cacheReadTokens, 6000)
        XCTAssertEqual(summary.outputTokens, 500)
        XCTAssertEqual(summary.totalTokens, 8000)
        // 2026-12-19T16:30Z == 2026-12-20T00:30+08:00
        XCTAssertEqual(summary.dailyTokens["2026-12-20"], 8000)
        XCTAssertEqual(summary.longestTurnSec, 180)
        XCTAssertEqual(summary.models["gemini-4-neon-xhigh"]?.steps, 2)
        XCTAssertEqual(summary.models["gemini-4-neon-xhigh"]?.tokens, 8000)
    }

    func testAGYScannerSplitsIdleGapsOver600Seconds() {
        let jsonl = """
        {"type":"USER_INPUT","created_at":"2026-12-18T10:00:00Z"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-18T10:04:00Z","input_tokens":100,"cache_read_tokens":0,"output_tokens":10}
        {"type":"GENERIC","created_at":"2026-12-18T18:00:00Z"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-18T18:02:00Z","input_tokens":100,"cache_read_tokens":0,"output_tokens":10}
        """

        let summary = AGYTranscriptFastScanner.scan(data: Data(jsonl.utf8), timeZone: shanghaiTZ)
        // First active segment = 240s, sleep gap = 28560s (ignored & split), second active segment = 120s.
        XCTAssertEqual(summary.longestTurnSec, 240)
        XCTAssertEqual(summary.totalTokens, 220)
    }

    func testChatGPTProfileFixtureDecoding() throws {
        let fixture = """
        {
          "profile": {
            "username": "tester",
            "display_name": "Tester"
          },
          "stats": {
            "lifetime_tokens": 2857814734,
            "peak_daily_tokens": 128347076,
            "current_streak_days": 5,
            "longest_streak_days": 32,
            "total_threads": 778,
            "longest_running_turn_sec": 6119,
            "daily_usage_buckets": [
              {"start_date": "2026-12-17", "tokens": 100},
              {"start_date": "2026-12-18", "tokens": 200}
            ],
            "cumulative_daily_usage_buckets": [
              {"start_date": "2026-12-17", "tokens": 100},
              {"start_date": "2026-12-18", "tokens": 300}
            ],
            "weekly_usage_buckets": [
              {"start_date": "2026-12-14", "tokens": 300}
            ]
          },
          "metadata": {
            "stats_as_of": "2026-12-18T23:59:59Z"
          }
        }
        """

        let snapshot = try ChatGPTCollector.decodeProfileResponse(data: Data(fixture.utf8))
        XCTAssertEqual(snapshot.source, .chatgpt)
        XCTAssertEqual(snapshot.lifetimeTokens, 2_857_814_734)
        XCTAssertEqual(snapshot.peakDailyTokens, 128_347_076)
        XCTAssertEqual(snapshot.currentStreakDays, 5)
        XCTAssertEqual(snapshot.longestStreakDays, 32)
        XCTAssertEqual(snapshot.totalThreads, 778)
        XCTAssertEqual(snapshot.longestRunningTurnSec, 6119)
        XCTAssertEqual(snapshot.dailyBuckets.count, 2)
        XCTAssertEqual(snapshot.dailyBuckets[0].chatgptTokens, 100)
        XCTAssertEqual(snapshot.statsAsOf, "2026-12-18T23:59:59Z")
    }

    func testCrossSourceMergePeakStreaksAndBuckets() {
        let referenceDate = Date(timeIntervalSince1970: DateKeyHelper.parseRFC3339Seconds("2026-12-20T01:00:00+08:00")!)

        // AGY active on 12-18, 12-20
        let agy = Aggregator.buildSingleSourceSnapshot(
            source: .agy,
            lifetimeTokens: 160,
            dailyMap: ["2026-12-18": 100, "2026-12-20": 60],
            longestRunningTurnSec: 900,
            totalThreads: 2,
            referenceDate: referenceDate,
            timeZone: shanghaiTZ
        )

        // ChatGPT active on 12-18, 12-19
        let gpt = Aggregator.buildSingleSourceSnapshot(
            source: .chatgpt,
            lifetimeTokens: 190,
            dailyMap: ["2026-12-18": 90, "2026-12-19": 100],
            longestRunningTurnSec: 1200,
            totalThreads: 3,
            referenceDate: referenceDate,
            timeZone: shanghaiTZ
        )

        let merged = Aggregator.merge(agy: agy, chatgpt: gpt, referenceDate: referenceDate, timeZone: shanghaiTZ)

        XCTAssertEqual(merged.lifetimeTokens, 350)
        // Combined peak on 12-18 is 100 + 90 = 190 (> both individual peaks of 100)
        XCTAssertEqual(merged.peakDailyTokens, 190)
        XCTAssertEqual(merged.longestRunningTurnSec, 1200)
        XCTAssertEqual(merged.totalThreads, 5)
        // Combined active days: 12-18, 12-19, 12-20 -> streak 3
        XCTAssertEqual(merged.longestStreakDays, 3)
        XCTAssertEqual(merged.currentStreakDays, 3)
        XCTAssertEqual(merged.cumulativeBuckets.last?.tokens, 350)
        XCTAssertEqual(merged.weeklyBuckets.reduce(0) { $0 + $1.tokens }, 350)
        XCTAssertEqual(merged.dailyBuckets.first(where: { $0.date == "2026-12-18" })?.agyTokens, 100)
        XCTAssertEqual(merged.dailyBuckets.first(where: { $0.date == "2026-12-18" })?.chatgptTokens, 90)
    }

    func testSQLiteIncrementalCacheAndPrune() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        let brainRoot = tempRoot.appendingPathComponent("brain", isDirectory: true)
        let convDir = brainRoot
            .appendingPathComponent("conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)

        let transcript = convDir.appendingPathComponent("transcript.jsonl")
        let line1 = "{\"type\":\"USER_INPUT\",\"created_at\":\"2026-12-19T08:00:00Z\"}\n{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-19T08:01:00Z\",\"model\":\"gemini-4-neon-xhigh\",\"input_tokens\":100,\"cache_read_tokens\":50,\"output_tokens\":20}\n"
        try line1.write(to: transcript, atomically: true, encoding: .utf8)

        let cache = UsageCacheStore(databaseURL: dbURL)
        let collector = AGYCollector(brainRoots: [brainRoot], timeZone: shanghaiTZ)

        let snap1 = await collector.collect(cache: cache)
        XCTAssertEqual(snap1.lifetimeTokens, 170)
        XCTAssertEqual(snap1.totalThreads, 1)

        // Second run with unchanged file -> hits cache (statusNote nil)
        let snap2 = await collector.collect(cache: cache)
        XCTAssertEqual(snap2.lifetimeTokens, 170)
        XCTAssertNil(snap2.statusNote)

        // Modify file -> re-scans and updates total
        let line2 = line1 + "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-19T08:02:00Z\",\"model\":\"gemini-4-neon-xhigh\",\"input_tokens\":200,\"cache_read_tokens\":100,\"output_tokens\":30}\n"
        try line2.write(to: transcript, atomically: true, encoding: .utf8)

        let snap3 = await collector.collect(cache: cache)
        XCTAssertEqual(snap3.lifetimeTokens, 500)
        XCTAssertNotNil(snap3.statusNote)

        // Delete file -> prunes cache
        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("brain/conv-1"))
        let snap4 = await collector.collect(cache: cache)
        XCTAssertEqual(snap4.lifetimeTokens, 0)
        let entries = await cache.loadAGYFileEntries()
        XCTAssertTrue(entries.isEmpty)
    }

    func testTotallyDisplayNameAndChartSeriesHelper() {
        XCTAssertEqual(UsageSource.all.displayName, "Totally")
        XCTAssertEqual(UsageSource.agy.displayName, "Antigravity")
        XCTAssertEqual(UsageSource.chatgpt.displayName, "ChatGPT")

        // Empty axis safety
        let emptyScale = ChartSeriesHelper.niceYAxis(maxValue: 0)
        XCTAssertEqual(emptyScale.maxValue, 1.0)
        XCTAssertEqual(emptyScale.ticks, [0])

        // Nice Y axis intervals
        let scale1 = ChartSeriesHelper.niceYAxis(maxValue: 3_825_718_014)
        XCTAssertGreaterThanOrEqual(scale1.maxValue, 3_825_718_014)
        XCTAssertEqual(scale1.ticks.first, 0)
        XCTAssertEqual(Double(scale1.ticks.last ?? 0), scale1.maxValue)
        XCTAssertTrue((3...6).contains(scale1.ticks.count))

        // Calendar densification fills missing gap days as flat plateaus and clamps monotonicity
        let sparse = [
            DailyBucket(date: "2026-12-01", tokens: 100, agyTokens: 60, chatgptTokens: 40),
            DailyBucket(date: "2026-12-04", tokens: 250, agyTokens: 150, chatgptTokens: 100),
            DailyBucket(date: "2026-12-05", tokens: 200, agyTokens: 120, chatgptTokens: 80) // noisy dip clamped
        ]
        let dense = ChartSeriesHelper.densifyCumulative(sparse)
        XCTAssertEqual(dense.count, 5)
        XCTAssertEqual(dense.map(\.date), ["2026-12-01", "2026-12-02", "2026-12-03", "2026-12-04", "2026-12-05"])
        XCTAssertEqual(dense.map(\.tokens), [100, 100, 100, 250, 250])

        // Fixed-length normalized resampling preserves [0, 1] bounds and monotonicity
        let samples = ChartSeriesHelper.sampleNormalized(dense, maxValue: 500, count: 160)
        XCTAssertEqual(samples.count, 160)
        XCTAssertEqual(samples.first ?? -1, 0.2, accuracy: 1e-9)
        XCTAssertEqual(samples.last ?? -1, 0.5, accuracy: 1e-9)
        for i in 1..<samples.count {
            XCTAssertGreaterThanOrEqual(samples[i], samples[i - 1])
            XCTAssertGreaterThanOrEqual(samples[i], 0.0)
            XCTAssertLessThanOrEqual(samples[i], 1.0)
        }
    }

    func testCodexFastScannerDedupAndForkSafety() {
        // Simulate a forked session whose first total_token_usage already includes 5,000,000 parent tokens,
        // followed by a duplicate event with the same cumulative tuple, and a real second turn.
        let jsonl = """
        {"timestamp":"2026-12-20T15:50:00.000Z","type":"session_meta","payload":{"id":"fork-1"}}
        {"timestamp":"2026-12-20T15:55:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4999000,"cached_input_tokens":4000000,"output_tokens":1000,"total_tokens":5000000},"last_token_usage":{"input_tokens":1200,"cached_input_tokens":800,"output_tokens":300,"total_tokens":1500}}}}
        {"timestamp":"2026-12-20T15:56:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4999000,"cached_input_tokens":4000000,"output_tokens":1000,"total_tokens":5000000},"last_token_usage":{"input_tokens":1200,"cached_input_tokens":800,"output_tokens":300,"total_tokens":1500}}}}
        {"timestamp":"2026-12-20T17:10:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5001000,"cached_input_tokens":4001000,"output_tokens":1400,"total_tokens":5002400},"last_token_usage":{"input_tokens":2000,"cached_input_tokens":1000,"output_tokens":400,"total_tokens":2400}}}}
        """

        let summary = CodexTranscriptFastScanner.scan(data: Data(jsonl.utf8), timeZone: shanghaiTZ)
        // Only unique last_token_usage events are summed (1500 + 2400 = 3900), never 5,000,000 inherited parent history.
        XCTAssertEqual(summary.totalTokens, 3900)
        XCTAssertEqual(summary.inputTokens, 3200)
        XCTAssertEqual(summary.cachedInputTokens, 1800)
        XCTAssertEqual(summary.outputTokens, 700)
        // 15:55Z == 23:55+08 (2026-12-20); 17:10Z == 01:10+08 (2026-12-21)
        XCTAssertEqual(summary.splitDailyTokens["2026-12-20|2026-12-20"], 1500)
        XCTAssertEqual(summary.splitDailyTokens["2026-12-20|2026-12-21"], 2400)
    }

    func testChatGPTDualReconciliationPrefersRemoteAndCompensatesLag() {
        let remote = ProviderSnapshot(
            source: .chatgpt,
            lifetimeTokens: 1_000,
            peakDailyTokens: 600,
            longestRunningTurnSec: 900,
            longestStreakDays: 2,
            currentStreakDays: 2,
            totalThreads: 10,
            dailyBuckets: [
                DailyBucket(date: "2026-12-16", tokens: 600, chatgptTokens: 600), // remote higher (web/cloud)
                DailyBucket(date: "2026-12-20", tokens: 400, chatgptTokens: 400)  // remote lagging
            ],
            weeklyBuckets: [],
            cumulativeBuckets: [
                DailyBucket(date: "2026-12-16", tokens: 600, chatgptTokens: 600),
                DailyBucket(date: "2026-12-20", tokens: 1_000, chatgptTokens: 1_000)
            ],
            fetchedAt: Date(timeIntervalSince1970: 1_797_790_000),
            statsAsOf: "2026-12-20"
        )

        let local = CodexLocalSummary(
            splitDailyTokens: [
                "2026-12-16|2026-12-16": 150, // lower than remote -> must keep remote 600
                "2026-12-20|2026-12-20": 500, // UTC 12-20 daytime
                "2026-12-20|2026-12-21": 300  // UTC 12-20 16:00-23:59 == Shanghai 12-21 00:00-07:59
            ],
            dailyTokensUTC: [
                "2026-12-16": 150,
                "2026-12-20": 800
            ],
            sessionCount: 5,
            totalTokens: 950
        )

        // Check at 2026-12-21 04:00+08 (localToday = 2026-12-21)
        let earlyMorning = Date(timeIntervalSince1970: DateKeyHelper.parseRFC3339Seconds("2026-12-21T04:00:00+08:00")!)
        let r1 = ChatGPTCollector.reconcile(
            remote: remote,
            local: local,
            staleReason: nil,
            now: earlyMorning,
            timeZone: shanghaiTZ
        )
        // Compensation on 2026-12-20 UTC = 800 - 400 = 400 -> lifetime = 1000 + 400 = 1400
        XCTAssertEqual(r1.lifetimeTokens, 1_400)
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-16" })?.tokens, 600) // remote wins
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-20" })?.tokens, 500) // 800 - 300 shifted
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-21" })?.tokens, 300) // shifted to localToday
        XCTAssertEqual(r1.cumulativeBuckets.last?.tokens, 1_400)
        XCTAssertEqual(r1.dailyBuckets.reduce(0) { $0 + $1.tokens }, 1_400)
        XCTAssertFalse(r1.isStaleCache)
        XCTAssertTrue(r1.statusNote?.contains("补齐延迟") ?? false)

        // Re-running with the same immutable `remote` must be strictly idempotent (zero double counting)
        let r2 = ChatGPTCollector.reconcile(
            remote: remote,
            local: local,
            staleReason: nil,
            now: earlyMorning,
            timeZone: shanghaiTZ
        )
        XCTAssertEqual(r2.lifetimeTokens, r1.lifetimeTokens)
        XCTAssertEqual(r2.dailyBuckets, r1.dailyBuckets)
    }

    func testCodexLocalCollectorIncrementalCacheAndPrune() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-codex-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        let sessionDir = tempRoot.appendingPathComponent("sessions/2026/12/20", isDirectory: true)
        let archivedDir = tempRoot.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archivedDir, withIntermediateDirectories: true)

        let f1 = sessionDir.appendingPathComponent("rollout-1.jsonl")
        let line1 = "{\"timestamp\":\"2026-12-20T10:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":100,\"cached_input_tokens\":20,\"output_tokens\":10,\"total_tokens\":110},\"last_token_usage\":{\"input_tokens\":100,\"cached_input_tokens\":20,\"output_tokens\":10,\"total_tokens\":110}}}}\n"
        try line1.write(to: f1, atomically: true, encoding: .utf8)

        let f2 = archivedDir.appendingPathComponent("rollout-2.jsonl")
        let line2 = "{\"timestamp\":\"2026-12-20T11:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":200,\"cached_input_tokens\":50,\"output_tokens\":25,\"total_tokens\":225},\"last_token_usage\":{\"input_tokens\":200,\"cached_input_tokens\":50,\"output_tokens\":25,\"total_tokens\":225}}}}\n"
        try line2.write(to: f2, atomically: true, encoding: .utf8)

        let cache = UsageCacheStore(databaseURL: dbURL)
        let collector = CodexLocalCollector(codexHomeURL: tempRoot, timeZone: shanghaiTZ)

        let s1 = await collector.collect(cache: cache)
        XCTAssertEqual(s1.sessionCount, 2)
        XCTAssertEqual(s1.totalTokens, 335)
        XCTAssertEqual(s1.dailyTokensUTC["2026-12-20"], 335)

        // Modify f1 -> incremental re-scan picks up updated total
        let line1Updated = line1 + "{\"timestamp\":\"2026-12-20T12:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":250,\"cached_input_tokens\":60,\"output_tokens\":30,\"total_tokens\":280},\"last_token_usage\":{\"input_tokens\":150,\"cached_input_tokens\":40,\"output_tokens\":20,\"total_tokens\":170}}}}\n"
        try line1Updated.write(to: f1, atomically: true, encoding: .utf8)

        let s2 = await collector.collect(cache: cache)
        XCTAssertEqual(s2.totalTokens, 505)

        // Remove archived file -> pruned from cache
        try FileManager.default.removeItem(at: f2)
        let s3 = await collector.collect(cache: cache)
        XCTAssertEqual(s3.sessionCount, 1)
        XCTAssertEqual(s3.totalTokens, 280)
        let entries = await cache.loadCodexFileEntries()
        XCTAssertEqual(entries.count, 1)
    }
}
