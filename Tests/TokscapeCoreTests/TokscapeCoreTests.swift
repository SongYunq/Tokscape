import Foundation
import SQLite3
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

    func testAGYAppendOnlyLedgerRetainsDeletedAndTruncatedSessions() async throws {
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

        // Truncate file -> monotonic guard preserves high-watermark 500 tokens
        try line1.write(to: transcript, atomically: true, encoding: .utf8)
        let snap4 = await collector.collect(cache: cache)
        XCTAssertEqual(snap4.lifetimeTokens, 500)
        XCTAssertEqual(snap4.totalThreads, 1)

        // Add independent side-chat session (300 tokens)
        let sideDir = brainRoot
            .appendingPathComponent("side-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: sideDir, withIntermediateDirectories: true)
        let sideTranscript = sideDir.appendingPathComponent("transcript.jsonl")
        let sideLine = "{\"type\":\"USER_INPUT\",\"created_at\":\"2026-12-19T09:00:00Z\"}\n{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-19T09:01:00Z\",\"model\":\"gemini-4-neon-xhigh\",\"input_tokens\":150,\"cache_read_tokens\":100,\"output_tokens\":50}\n"
        try sideLine.write(to: sideTranscript, atomically: true, encoding: .utf8)

        let snap5 = await collector.collect(cache: cache)
        XCTAssertEqual(snap5.lifetimeTokens, 800)
        XCTAssertEqual(snap5.totalThreads, 2)

        // Delete side-chat -> ledger retains its tokens and reports 1 retained deleted session
        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("brain/side-1"))
        let snap6 = await collector.collect(cache: cache)
        XCTAssertEqual(snap6.lifetimeTokens, 800)
        XCTAssertEqual(snap6.totalThreads, 2)
        XCTAssertTrue(snap6.statusNote?.contains("账本") ?? false)
        XCTAssertTrue(snap6.statusNote?.contains("1") ?? false)

        // Delete remaining main session (discovered is now empty) -> ledger still retains all 2 sessions / 800 tokens
        try FileManager.default.removeItem(at: tempRoot.appendingPathComponent("brain/conv-1"))
        let snap7 = await collector.collect(cache: cache)
        XCTAssertEqual(snap7.lifetimeTokens, 800)
        XCTAssertEqual(snap7.totalThreads, 2)
        XCTAssertTrue(snap7.statusNote?.contains("2") ?? false)
        let entries = await cache.loadAGYFileEntries()
        XCTAssertEqual(entries.count, 2)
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

    func testChatGPTLedgerProjectionFromZeroAndConservedLocalShift() {
        let ledger: [String: ChatGPTDailyLedgerRow] = [
            "2026-12-16": ChatGPTDailyLedgerRow(date: "2026-12-16", remoteTokens: 600, localTokens: 150), // remote higher (web/cloud)
            "2026-12-20": ChatGPTDailyLedgerRow(date: "2026-12-20", remoteTokens: 400, localTokens: 800)  // local ahead of remote
        ]
        let meta = ChatGPTLedgerMeta(
            longestRunningTurnSec: 900,
            totalThreads: 10,
            lastRemoteSyncAt: Date(timeIntervalSince1970: 1_797_790_000),
            lastStatsAsOf: "2026-12-20"
        )
        let local = CodexLocalSummary(
            splitDailyTokens: [
                "2026-12-16|2026-12-16": 150,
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

        // Check at 2026-12-21 04:00+08
        let earlyMorning = Date(timeIntervalSince1970: DateKeyHelper.parseRFC3339Seconds("2026-12-21T04:00:00+08:00")!)
        let r1 = ChatGPTCollector.buildSnapshotFromLedger(
            ledger: ledger,
            meta: meta,
            local: local,
            staleReason: nil,
            now: earlyMorning,
            timeZone: shanghaiTZ
        )

        // Zero-based exact conservation: 600 + 500 + 300 = 1400
        XCTAssertEqual(r1.lifetimeTokens, 1_400)
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-16" })?.tokens, 600) // remote wins
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-20" })?.tokens, 500) // 800 - 300 shifted
        XCTAssertEqual(r1.dailyBuckets.first(where: { $0.date == "2026-12-21" })?.tokens, 300) // shifted to local day
        XCTAssertEqual(r1.dailyBuckets.reduce(0) { $0 + $1.tokens }, 1_400)
        XCTAssertEqual(r1.cumulativeBuckets.first?.tokens, 600)
        XCTAssertEqual(r1.cumulativeBuckets.last?.tokens, 1_400)
        XCTAssertEqual(r1.longestRunningTurnSec, 900)
        XCTAssertEqual(r1.totalThreads, 10)
        XCTAssertFalse(r1.isStaleCache)
        XCTAssertTrue(r1.statusNote?.contains("本地实时领先") ?? false)

        // Projecting on the next day (2026-12-22) keeps the 300 tokens on 2026-12-21 without bouncing back.
        let nextDay = Date(timeIntervalSince1970: DateKeyHelper.parseRFC3339Seconds("2026-12-22T12:00:00+08:00")!)
        let r2 = ChatGPTCollector.buildSnapshotFromLedger(
            ledger: ledger,
            meta: meta,
            local: local,
            staleReason: nil,
            now: nextDay,
            timeZone: shanghaiTZ
        )
        XCTAssertEqual(r2.lifetimeTokens, 1_400)
        XCTAssertEqual(r2.dailyBuckets, r1.dailyBuckets)
        XCTAssertEqual(r2.cumulativeBuckets, r1.cumulativeBuckets)
    }

    func testChatGPTLocalLedgerMonotonicAndSurvivesRemoteWindowDrop() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-gpt-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = UsageCacheStore(databaseURL: tempRoot.appendingPathComponent("cache.sqlite"))

        // Initial merge: remote has an old day + lagging today; local leads today.
        let m1 = await cache.mergeChatGPTDailyLedger(
            remoteDaily: ["2025-03-01": 500, "2026-12-20": 400],
            localDailyUTC: ["2026-12-20": 800]
        )
        XCTAssertEqual(m1.values.reduce(Int64(0)) { $0 + $1.effectiveTokens }, 1_300)

        // Remote rolling 365-day window drops 2025-03-01 and local files are cleared; remote now exceeds 800 on 12-20.
        let m2 = await cache.mergeChatGPTDailyLedger(
            remoteDaily: ["2026-12-20": 900, "2026-12-21": 200],
            localDailyUTC: [:]
        )
        XCTAssertEqual(m2["2025-03-01"]?.effectiveTokens, 500)
        XCTAssertEqual(m2["2026-12-20"]?.remoteTokens, 900)
        XCTAssertEqual(m2["2026-12-20"]?.localTokens, 800)
        XCTAssertEqual(m2["2026-12-20"]?.effectiveTokens, 900)
        XCTAssertEqual(m2["2026-12-21"]?.effectiveTokens, 200)
        XCTAssertEqual(m2.values.reduce(Int64(0)) { $0 + $1.effectiveTokens }, 1_600)

        // Lower remote value must never reduce existing high-watermark.
        let m3 = await cache.mergeChatGPTDailyLedger(
            remoteDaily: ["2026-12-20": 100],
            localDailyUTC: [:]
        )
        XCTAssertEqual(m3["2026-12-20"]?.remoteTokens, 900)
        XCTAssertEqual(m3["2026-12-20"]?.effectiveTokens, 900)
    }

    func testChatGPTLedgerSeedsFromLegacyRemoteSnapshotCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-gpt-seed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = UsageCacheStore(databaseURL: tempRoot.appendingPathComponent("cache.sqlite"))
        let syncedAt = Date(timeIntervalSince1970: 1_797_790_000)
        let legacyRemote = ProviderSnapshot(
            source: .chatgpt,
            lifetimeTokens: 1_000,
            peakDailyTokens: 600,
            longestRunningTurnSec: 420,
            longestStreakDays: 2,
            currentStreakDays: 2,
            totalThreads: 12,
            dailyBuckets: [
                DailyBucket(date: "2026-12-16", tokens: 600, chatgptTokens: 600),
                DailyBucket(date: "2026-12-20", tokens: 400, chatgptTokens: 400)
            ],
            fetchedAt: syncedAt,
            statsAsOf: "2026-12-20",
            isStaleCache: false
        )
        await cache.saveSnapshot(legacyRemote, forKey: ChatGPTCollector.remoteCacheKey)

        let missingAuth = tempRoot.appendingPathComponent("missing-auth.json")
        let collector = ChatGPTCollector(
            authFileURL: missingAuth,
            localCollector: CodexLocalCollector(codexHomeURL: tempRoot, timeZone: shanghaiTZ),
            timeZone: shanghaiTZ
        )
        let snapshot = await collector.collect(cache: cache, forceRefresh: false)
        XCTAssertTrue(snapshot.isStaleCache)
        XCTAssertEqual(snapshot.lifetimeTokens, 1_000)
        XCTAssertEqual(snapshot.longestRunningTurnSec, 420)
        XCTAssertEqual(snapshot.totalThreads, 12)
        XCTAssertEqual(snapshot.statsAsOf, "2026-12-20")
        XCTAssertTrue(snapshot.statusNote?.contains("当前展示本地账本") ?? false)

        let ledger = await cache.loadChatGPTDailyLedger()
        XCTAssertEqual(ledger["2026-12-16"]?.remoteTokens, 600)
        XCTAssertEqual(ledger["2026-12-20"]?.remoteTokens, 400)
        let meta = await cache.loadChatGPTLedgerMeta()
        XCTAssertEqual(meta.longestRunningTurnSec, 420)
        XCTAssertEqual(meta.totalThreads, 12)
        XCTAssertEqual(meta.lastStatsAsOf, "2026-12-20")
        XCTAssertNotNil(meta.lastRemoteSyncAt)
    }

    func testCodexAppendOnlyLedgerRetainsDeletedAndDeduplicatesArchivedMoves() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-codex-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        let sessionDir = tempRoot.appendingPathComponent("sessions/2026/12/20", isDirectory: true)
        let archivedDir = tempRoot.appendingPathComponent("archived_sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archivedDir, withIntermediateDirectories: true)

        let id1 = "01a29391-3416-7160-894d-015c3d1576c3"
        let id2 = "01a29391-3416-7160-894d-015c3d1576c4"
        let f1Name = "rollout-2026-12-20T10-00-00-\(id1).jsonl"
        let f2Name = "rollout-2026-12-20T11-00-00-\(id2).jsonl"

        XCTAssertEqual(CodexLocalCollector.canonicalFileKey(forPath: "/tmp/sessions/\(f1Name)"), id1)
        XCTAssertEqual(CodexLocalCollector.canonicalFileKey(forPath: "/tmp/archived_sessions/\(f1Name)"), id1)
        XCTAssertEqual(CodexLocalCollector.canonicalFileKey(forPath: "/tmp/sessions/rollout-custom.jsonl"), "rollout-custom.jsonl")

        let f1 = sessionDir.appendingPathComponent(f1Name)
        let line1 = "{\"timestamp\":\"2026-12-20T10:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":100,\"cached_input_tokens\":20,\"output_tokens\":10,\"total_tokens\":110},\"last_token_usage\":{\"input_tokens\":100,\"cached_input_tokens\":20,\"output_tokens\":10,\"total_tokens\":110}}}}\n"
        try line1.write(to: f1, atomically: true, encoding: .utf8)

        let f2 = archivedDir.appendingPathComponent(f2Name)
        let line2 = "{\"timestamp\":\"2026-12-20T11:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":200,\"cached_input_tokens\":50,\"output_tokens\":25,\"total_tokens\":225},\"last_token_usage\":{\"input_tokens\":200,\"cached_input_tokens\":50,\"output_tokens\":25,\"total_tokens\":225}}}}\n"
        try line2.write(to: f2, atomically: true, encoding: .utf8)

        let cache = UsageCacheStore(databaseURL: dbURL)
        let collector = CodexLocalCollector(codexHomeURL: tempRoot, timeZone: shanghaiTZ)

        let s1 = await collector.collect(cache: cache)
        XCTAssertEqual(s1.sessionCount, 2)
        XCTAssertEqual(s1.totalTokens, 335)
        XCTAssertEqual(s1.dailyTokensUTC["2026-12-20"], 335)

        // Modify f1 -> incremental re-scan picks up updated total (280 + 225 = 505)
        let line1Updated = line1 + "{\"timestamp\":\"2026-12-20T12:00:00Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":250,\"cached_input_tokens\":60,\"output_tokens\":30,\"total_tokens\":280},\"last_token_usage\":{\"input_tokens\":150,\"cached_input_tokens\":40,\"output_tokens\":20,\"total_tokens\":170}}}}\n"
        try line1Updated.write(to: f1, atomically: true, encoding: .utf8)

        let s2 = await collector.collect(cache: cache)
        XCTAssertEqual(s2.totalTokens, 505)

        // Move f1 from sessions/ to archived_sessions/ -> canonical UUID key prevents double counting
        let f1Archived = archivedDir.appendingPathComponent(f1Name)
        try FileManager.default.moveItem(at: f1, to: f1Archived)
        let s3 = await collector.collect(cache: cache)
        XCTAssertEqual(s3.sessionCount, 2)
        XCTAssertEqual(s3.totalTokens, 505)

        // Truncate f1 -> monotonic guard retains high-watermark 280 for f1 (total remains 505)
        try line1.write(to: f1Archived, atomically: true, encoding: .utf8)
        let s4 = await collector.collect(cache: cache)
        XCTAssertEqual(s4.sessionCount, 2)
        XCTAssertEqual(s4.totalTokens, 505)

        // Remove f2 -> ledger keeps both sessions and full 505 tokens
        try FileManager.default.removeItem(at: f2)
        let s5 = await collector.collect(cache: cache)
        XCTAssertEqual(s5.sessionCount, 2)
        XCTAssertEqual(s5.totalTokens, 505)

        // Remove f1 too (discovered is empty) -> ledger still retains all 2 sessions / 505 tokens
        try FileManager.default.removeItem(at: f1Archived)
        let s6 = await collector.collect(cache: cache)
        XCTAssertEqual(s6.sessionCount, 2)
        XCTAssertEqual(s6.totalTokens, 505)
        let entries = await cache.loadCodexFileEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertNotNil(entries[id1])
        XCTAssertNotNil(entries[id2])
    }

    func testCodexLegacyFullPathKeyMigrationDeduplicates() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-codex-mig-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        let uuid = "01A29391-3416-7160-894D-015C3D1576C3"
        let lowerUUID = uuid.lowercased()
        let sessionsPath = "/Users/tester/.codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-\(uuid).jsonl"
        let archivedPath = "/Users/tester/.codex/archived_sessions/rollout-2026-12-20T10-00-00-\(lowerUUID).jsonl"

        // Seed legacy schema & full-path keys before UsageCacheStore runs migration
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let setupSQL = """
        CREATE TABLE codex_file_cache (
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
        INSERT INTO codex_file_cache VALUES (
            '\(sessionsPath)', '\(sessionsPath)', 1000, 500, 'Asia/Shanghai',
            80, 10, 20, 100, '{"2026-12-20|2026-12-20":100}'
        );
        INSERT INTO codex_file_cache VALUES (
            '\(archivedPath)', '\(archivedPath)', 2000, 900, 'Asia/Shanghai',
            200, 30, 50, 250, '{"2026-12-20|2026-12-20":250}'
        );
        PRAGMA user_version = 3;
        """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Opening UsageCacheStore must migrate both legacy keys into 1 canonical lowercase UUID keeping 250 tokens
        let cache = UsageCacheStore(databaseURL: dbURL)
        let entries = await cache.loadCodexFileEntries()
        XCTAssertEqual(entries.count, 1)
        let migrated = try XCTUnwrap(entries[lowerUUID])
        XCTAssertEqual(migrated.summary.totalTokens, 250)
        XCTAssertEqual(migrated.path, archivedPath)
        XCTAssertEqual(migrated.mtimeMs, 2000)
        XCTAssertEqual(migrated.fileSize, 900)
    }

    func testCodexScannerHybridTokenUsageRecordCapturesCompactionAndLegacyTurns() {
        let jsonl = """
        {"timestamp":"2026-08-10T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":900,"cached_input_tokens":200,"output_tokens":100,"total_tokens":1000},"last_token_usage":{"input_tokens":900,"cached_input_tokens":200,"output_tokens":100,"total_tokens":1000}}}}
        {"timestamp":"2026-12-20T15:55:00.000Z","type":"token_usage_record","payload":{"response_id":"resp-1","usage":{"input_tokens":1800,"cached_input_tokens":1000,"output_tokens":200,"total_tokens":2000}}}
        {"timestamp":"2026-12-20T15:55:01.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2700,"cached_input_tokens":1200,"output_tokens":300,"total_tokens":3000},"last_token_usage":{"input_tokens":1800,"cached_input_tokens":1000,"output_tokens":200,"total_tokens":2000}}}}
        {"timestamp":"2026-12-20T15:55:02.000Z","type":"token_usage_record","payload":{"response_id":"resp-1","usage":{"input_tokens":1800,"cached_input_tokens":1000,"output_tokens":200,"total_tokens":2000}}}
        {"timestamp":"2026-12-20T17:10:00.000Z","type":"token_usage_record","payload":{"response_id":"resp-compact","usage":{"input_tokens":4500,"cached_input_tokens":3000,"output_tokens":500,"total_tokens":5000}}}
        """

        let summary = CodexTranscriptFastScanner.scan(data: Data(jsonl.utf8), timeZone: shanghaiTZ)
        XCTAssertEqual(summary.totalTokens, 8000)
        XCTAssertEqual(summary.inputTokens, 7200)
        XCTAssertEqual(summary.cachedInputTokens, 4200)
        XCTAssertEqual(summary.outputTokens, 800)
        XCTAssertEqual(summary.splitDailyTokens["2026-08-10|2026-08-10"], 1000)
        XCTAssertEqual(summary.splitDailyTokens["2026-12-20|2026-12-20"], 2000)
        XCTAssertEqual(summary.splitDailyTokens["2026-12-20|2026-12-21"], 5000)
    }

    func testCodexScannerUpgradeVersionInvalidatesMetadataWithoutLosingDeletedLedger() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-codex-upgrade-\(UUID().uuidString)", isDirectory: true)
        let sessionDir = tempRoot.appendingPathComponent("sessions/2026/12/20", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let id1 = "01a29391-3416-7160-894d-015c3d1576c3"
        let id2 = "01a29391-3416-7160-894d-015c3d1576c9"
        let liveFile = sessionDir.appendingPathComponent("rollout-2026-12-20T10-00-00-\(id1).jsonl")
        let jsonl = """
        {"timestamp":"2026-12-20T10:00:00.000Z","type":"token_usage_record","payload":{"response_id":"resp-a","usage":{"input_tokens":180,"cached_input_tokens":50,"output_tokens":20,"total_tokens":200}}}
        {"timestamp":"2026-12-20T10:00:01.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":180,"cached_input_tokens":50,"output_tokens":20,"total_tokens":200},"last_token_usage":{"input_tokens":180,"cached_input_tokens":50,"output_tokens":20,"total_tokens":200}}}}
        {"timestamp":"2026-12-20T10:05:00.000Z","type":"token_usage_record","payload":{"response_id":"resp-compact","usage":{"input_tokens":450,"cached_input_tokens":200,"output_tokens":50,"total_tokens":500}}}
        """
        try jsonl.write(to: liveFile, atomically: true, encoding: .utf8)

        let attrs = try liveFile.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtimeMs = Int64((attrs.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0)
        let fileSize = Int64(attrs.fileSize ?? 0)

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let setupSQL = """
        CREATE TABLE codex_file_cache (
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
        INSERT INTO codex_file_cache VALUES (
            '\(id1)', '\(liveFile.path)', \(mtimeMs), \(fileSize), 'Asia/Shanghai',
            180, 50, 20, 200, '{"2026-12-20|2026-12-20":200}'
        );
        INSERT INTO codex_file_cache VALUES (
            '\(id2)', '/deleted/rollout-\(id2).jsonl', 1000, 500, 'Asia/Shanghai',
            250, 50, 50, 300, '{"2026-12-19|2026-12-19":300}'
        );
        """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        // Opening UsageCacheStore must bump user_version to 3 and invalidate metadata while preserving deleted rows.
        let cache = UsageCacheStore(databaseURL: dbURL)
        let collector = CodexLocalCollector(codexHomeURL: tempRoot, timeZone: shanghaiTZ)
        let summary = await collector.collect(cache: cache)
        XCTAssertEqual(summary.sessionCount, 2)
        XCTAssertEqual(summary.totalTokens, 1000) // id1 re-scanned (700) + deleted id2 retained (300)

        var checkDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &checkDB, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(checkDB, "PRAGMA user_version;", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 3)
        sqlite3_finalize(stmt)
        sqlite3_close(checkDB)
    }

    func testCodexThirdPartyProviderNotSwallowedByRemoteAndMigratesCleanlyWithoutDoubleCount() async throws {
        // 1. Verify scanner captures model_provider from session_meta.
        let akileJSONL = """
        {"timestamp":"2026-12-22T02:00:00.000Z","type":"session_meta","payload":{"id":"a1","model_provider":"Akile"}}
        {"timestamp":"2026-12-22T02:01:00.000Z","type":"token_usage_record","payload":{"response_id":"r-akile","usage":{"input_tokens":180,"cached_input_tokens":0,"output_tokens":20,"total_tokens":200}}}
        """
        let openaiJSONL = """
        {"timestamp":"2026-12-22T03:00:00.000Z","type":"session_meta","payload":{"id":"o1","model_provider":"openai"}}
        {"timestamp":"2026-12-22T03:01:00.000Z","type":"token_usage_record","payload":{"response_id":"r-openai","usage":{"input_tokens":360,"cached_input_tokens":0,"output_tokens":40,"total_tokens":400}}}
        """
        let akileSummary = CodexTranscriptFastScanner.scan(data: Data(akileJSONL.utf8), timeZone: shanghaiTZ)
        XCTAssertEqual(akileSummary.modelProvider, "akile")
        XCTAssertTrue(akileSummary.isThirdPartyProvider)
        let openaiSummary = CodexTranscriptFastScanner.scan(data: Data(openaiJSONL.utf8), timeZone: shanghaiTZ)
        XCTAssertEqual(openaiSummary.modelProvider, "openai")
        XCTAssertFalse(openaiSummary.isThirdPartyProvider)

        // 2. Verify same-day web ChatGPT + third-party API does NOT swallow third-party usage.
        let ledger: [String: ChatGPTDailyLedgerRow] = [
            "2026-12-22": ChatGPTDailyLedgerRow(
                date: "2026-12-22",
                remoteTokens: 50_000_000,
                localTokens: 10_000_000,
                thirdPartyTokens: 20_000_000
            )
        ]
        let meta = ChatGPTLedgerMeta(lastRemoteSyncAt: Date(timeIntervalSince1970: 1_797_900_000))
        let snapshot = ChatGPTCollector.buildSnapshotFromLedger(
            ledger: ledger,
            meta: meta,
            local: .empty,
            staleReason: nil,
            timeZone: shanghaiTZ
        )
        XCTAssertEqual(snapshot.lifetimeTokens, 70_000_000)
        XCTAssertEqual(snapshot.dailyBuckets.first?.tokens, 70_000_000)
        XCTAssertTrue(snapshot.statusNote?.contains("含第三方 API") ?? false)

        // 3. Verify v2 -> v3 migration cleanly splits previously mixed local_tokens without double counting.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokscape-codex-v3-\(UUID().uuidString)", isDirectory: true)
        let sessionDir = tempRoot.appendingPathComponent("sessions/2026/12/22", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let idOpenAI = "01a29900-0000-7000-8000-000000000001"
        let idAkile = "01a29900-0000-7000-8000-000000000002"
        let fOpenAI = sessionDir.appendingPathComponent("rollout-2026-12-22T03-00-00-\(idOpenAI).jsonl")
        let fAkile = sessionDir.appendingPathComponent("rollout-2026-12-22T02-00-00-\(idAkile).jsonl")
        try openaiJSONL.write(to: fOpenAI, atomically: true, encoding: .utf8)
        try akileJSONL.write(to: fAkile, atomically: true, encoding: .utf8)

        let dbURL = tempRoot.appendingPathComponent("cache.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let seedV2SQL = """
        CREATE TABLE codex_file_cache (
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
        CREATE TABLE chatgpt_daily_ledger (
            date TEXT PRIMARY KEY,
            remote_tokens INTEGER NOT NULL DEFAULT 0,
            local_tokens INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO chatgpt_daily_ledger (date, remote_tokens, local_tokens) VALUES ('2026-12-22', 500, 600);
        PRAGMA user_version = 2;
        """
        XCTAssertEqual(sqlite3_exec(db, seedV2SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let cache = UsageCacheStore(databaseURL: dbURL)
        let missingAuth = tempRoot.appendingPathComponent("missing-auth.json")
        let collector = ChatGPTCollector(
            authFileURL: missingAuth,
            localCollector: CodexLocalCollector(codexHomeURL: tempRoot, timeZone: shanghaiTZ),
            timeZone: shanghaiTZ
        )
        let migratedSnap = await collector.collect(cache: cache, forceRefresh: false)
        let migratedLedger = await cache.loadChatGPTDailyLedger()
        let row = try XCTUnwrap(migratedLedger["2026-12-22"])
        XCTAssertEqual(row.remoteTokens, 500)
        XCTAssertEqual(row.localTokens, 400)
        XCTAssertEqual(row.thirdPartyTokens, 200)
        XCTAssertEqual(row.effectiveTokens, 700) // max(500, 400) + 200 (zero swallow, zero double count)
        XCTAssertEqual(migratedSnap.lifetimeTokens, 700)
    }

    func testAGYScannerFallbackTimestampWhenCreatedAtMissing() {
        let jsonlInherit = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","created_at":"2026-12-19T16:30:00Z"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","input_tokens":100,"cache_read_tokens":200,"output_tokens":50}
        """
        let s1 = AGYTranscriptFastScanner.scan(data: Data(jsonlInherit.utf8), timeZone: shanghaiTZ)
        XCTAssertEqual(s1.totalTokens, 350)
        XCTAssertEqual(s1.dailyTokens["2026-12-20"], 350)
        XCTAssertEqual(s1.dailyTokens.values.reduce(0, +), s1.totalTokens)

        let jsonlNoTs = """
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","model":"gemini-4-neon-xhigh","input_tokens":400,"cache_read_tokens":500,"output_tokens":100}
        """
        let fallback = DateKeyHelper.parseRFC3339Seconds("2026-12-21T02:00:00+08:00")!
        let s2 = AGYTranscriptFastScanner.scan(data: Data(jsonlNoTs.utf8), timeZone: shanghaiTZ, fallbackTimestamp: fallback)
        XCTAssertEqual(s2.totalTokens, 1000)
        XCTAssertEqual(s2.dailyTokens["2026-12-21"], 1000)
        XCTAssertEqual(s2.dailyTokens.values.reduce(0, +), s2.totalTokens)
    }
}
