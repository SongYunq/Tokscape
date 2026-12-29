import Foundation
import SQLite3
import XCTest
@testable import TokscapeCore

/// Each test owns its session. No shared handlers or requests to live services.
private final class UsageProfileProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let threads: Int
        let days: [(String, Int)]
        switch request.value(forHTTPHeaderField: "ChatGPT-Account-ID") {
        case "fixture-a":
            threads = 3
            days = [("2026-12-22", 120)]
        case "fixture-b":
            threads = 2
            days = [("2026-12-22", 20)]
        case "fixture-two-days":
            threads = 4
            days = [("2026-12-22", 120), ("2026-12-23", 30)]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let buckets = days.map { day, tokens in
            #"{"start_date":"\#(day)","tokens":\#(tokens)}"#
        }.joined(separator: ",")
        let json = """
        {"stats":{"total_threads":\(threads),"daily_usage_buckets":[\(buckets)]}}
        """
        let response = HTTPURLResponse(
            url: ChatGPTCollector.profileEndpoint, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class UnifiedUsageFixture: Sendable {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("tokscape-unified-\(UUID().uuidString)", isDirectory: true)
    let session: URLSession
    var database: URL { home.appendingPathComponent("cache.sqlite") }
    var auth: URL { home.appendingPathComponent("auth.json") }

    init() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageProfileProtocol.self]
        session = URLSession(configuration: config)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func tearDown() throws {
        session.invalidateAndCancel()
        try FileManager.default.removeItem(at: home)
    }

    func service(timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> UsageService {
        UsageService(
            cache: UsageCacheStore(databaseURL: database),
            agyCollector: AGYCollector(brainRoots: [], timeZone: timeZone),
            chatgptCollector: ChatGPTCollector(
                authFileURL: auth,
                session: session,
                localCollector: CodexLocalCollector(codexHomeURL: home, timeZone: timeZone),
                timeZone: timeZone
            )
        )
    }

    func signIn(_ account: String) throws {
        let json = #"{"tokens":{"access_token":"fixture","account_id":"\#(account)"}}"#
        try json.write(to: auth, atomically: true, encoding: .utf8)
    }

    func addSession(
        _ id: String, tokens: Int, provider: String = "openai", account: String? = nil,
        authMode: String? = nil, timestamp: String = "2026-12-22T10:00:00Z"
    ) throws {
        let sessions = home.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        var meta = ["id": id, "model_provider": provider]
        meta["account_id"] = account
        meta["auth_mode"] = authMode
        let payload = try JSONSerialization.data(withJSONObject: meta)
        let jsonl = """
        {"timestamp":"\(timestamp)","type":"session_meta","payload":\(String(decoding: payload, as: UTF8.self))}
        {"timestamp":"\(timestamp)","type":"token_usage_record","payload":{"response_id":"response-\(id)","usage":{"total_tokens":\(tokens)}}}
        """
        try jsonl.write(to: sessions.appendingPathComponent("\(id).jsonl"), atomically: true, encoding: .utf8)
    }

    func seedDatabase(_ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(handle)))
    }
}

final class UnifiedUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: DateKeyHelper.parseRFC3339Seconds("2026-12-23T12:00:00Z")!)

    private func makeFixture() throws -> UnifiedUsageFixture {
        let fixture = try UnifiedUsageFixture()
        addTeardownBlock { try fixture.tearDown() }
        return fixture
    }

    func testAccountSwitchBypassesOtherAccountsThrottleAndSurvivesRestart() async throws {
        let fixture = try makeFixture()
        do {
            let service = fixture.service()
            try fixture.signIn("fixture-a")
            let a = await service.refresh(forceRemote: false, now: now)
            XCTAssertEqual(a.chatgpt.lifetimeTokens, 120)
            try fixture.signIn("fixture-b")
            let b = await service.refresh(forceRemote: false, now: now.addingTimeInterval(1))
            XCTAssertEqual(b.chatgpt.lifetimeTokens, 140)
            XCTAssertEqual(b.chatgpt.totalThreads, 5)
            XCTAssertFalse(b.chatgpt.isStaleCache)
            for account in ["fixture-b", "fixture-a", "fixture-b"] {
                try fixture.signIn(account)
                let again = await service.refresh(forceRemote: true, now: now.addingTimeInterval(2))
                XCTAssertEqual(again.combined.lifetimeTokens, 140)
                XCTAssertEqual(again.combined.totalThreads, 5)
            }
        }
        let restarted = fixture.service()
        let cached = await restarted.loadCachedDashboard(now: now.addingTimeInterval(3))
        XCTAssertEqual(cached?.combined.lifetimeTokens, 140)
        try fixture.signIn("fixture-a")
        let reloaded = await restarted.refresh(forceRemote: true, now: now.addingTimeInterval(90))
        XCTAssertEqual(reloaded.chatgpt.dailyBuckets.map(\.tokens), [140])
        XCTAssertEqual(reloaded.chatgpt.totalThreads, 5)
    }

    func testLegacyGlobalRemoteTotalIsNotAddedAgainWhenItsAccountSyncs() async throws {
        let fixture = try makeFixture()
        try fixture.seedDatabase("""
            CREATE TABLE chatgpt_daily_ledger (
                date TEXT PRIMARY KEY, remote_tokens INTEGER NOT NULL DEFAULT 0,
                local_tokens INTEGER NOT NULL DEFAULT 0, third_party_tokens INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO chatgpt_daily_ledger VALUES ('2026-12-22', 120, 0, 0);
            PRAGMA user_version = 3;
            """)
        let service = fixture.service()
        let offline = await service.refresh(forceRemote: true, now: now)
        XCTAssertEqual(offline.chatgpt.lifetimeTokens, 120)
        try fixture.signIn("fixture-a")
        let a = await service.refresh(forceRemote: true, now: now.addingTimeInterval(1))
        XCTAssertEqual(a.chatgpt.lifetimeTokens, 120)
        try fixture.signIn("fixture-b")
        let b = await service.refresh(forceRemote: true, now: now.addingTimeInterval(2))
        XCTAssertEqual(b.chatgpt.lifetimeTokens, 140)
    }

    func testOfficialUsageIsReconciledWithinEachAccountBeforeSumming() async throws {
        let fixture = try makeFixture()
        try fixture.addSession("local-a", tokens: 60, account: "fixture-a", authMode: "chatgpt")
        try fixture.addSession("local-b", tokens: 50, account: "fixture-b", authMode: "chatgpt")
        let service = fixture.service()
        try fixture.signIn("fixture-a")
        let first = await service.refresh(forceRemote: true, now: now)
        XCTAssertEqual(first.chatgpt.lifetimeTokens, 170) // A 120 (includes 60), B local 50
        try fixture.signIn("fixture-b")
        let second = await service.refresh(forceRemote: true, now: now.addingTimeInterval(1))
        XCTAssertEqual(second.chatgpt.lifetimeTokens, 170) // max(120, 60) + max(20, 50)
        XCTAssertEqual(second.chatgpt.totalThreads, 5)
    }

    func testIndependentAPIUsageAndSessionsAreAddedOnceAlongsideOfficialAccounts() async throws {
        let fixture = try makeFixture()
        try fixture.addSession("official", tokens: 60, account: "fixture-a", authMode: "chatgpt")
        try fixture.addSession("direct-api", tokens: 40, authMode: "apikey")
        try fixture.addSession("partner-one", tokens: 15, provider: "partner-one")
        try fixture.addSession("partner-two", tokens: 25, provider: "partner-two")
        let service = fixture.service()
        try fixture.signIn("fixture-a")
        let first = await service.refresh(forceRemote: true, now: now)
        XCTAssertEqual(first.chatgpt.lifetimeTokens, 200) // 120 + 40 + 15 + 25
        XCTAssertEqual(first.chatgpt.totalThreads, 6) // 3 remote, 3 independent
        try fixture.signIn("fixture-b")
        for offset in [1.0, 2.0] {
            let all = await service.refresh(forceRemote: true, now: now.addingTimeInterval(offset))
            XCTAssertEqual(all.chatgpt.lifetimeTokens, 220)
            XCTAssertEqual(all.chatgpt.totalThreads, 8)
            XCTAssertEqual(all.combined.cumulativeBuckets.last?.tokens, 220)
        }
    }

    func testAccountTotalsAndAPIUsageSurviveLocalMidnightProjection() async throws {
        let fixture = try makeFixture()
        let late = "2026-12-22T17:00:00Z" // 01:00 the next day in Shanghai
        try fixture.addSession("official", tokens: 40, account: "fixture-two-days", authMode: "chatgpt", timestamp: late)
        try fixture.addSession("api", tokens: 10, authMode: "apikey", timestamp: late)
        let service = fixture.service(timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        try fixture.signIn("fixture-two-days")
        _ = await service.refresh(forceRemote: true, now: now)
        try fixture.signIn("fixture-b")
        let result = await service.refresh(forceRemote: true, now: now.addingTimeInterval(1))
        XCTAssertEqual(result.chatgpt.dailyBuckets.map(\.date), ["2026-12-22", "2026-12-23"])
        XCTAssertEqual(result.chatgpt.dailyBuckets.map(\.tokens), [100, 80]) // 120+20-40, 30+40+10
        XCTAssertEqual(result.chatgpt.lifetimeTokens, 180)
        XCTAssertEqual(result.combined.cumulativeBuckets.last?.tokens, 180)
    }

    func testTemporarilyMissingV2SessionReclassifiedAsThirdPartyDoesNotDoubleCount() async throws {
        let fixture = try makeFixture()
        try fixture.seedDatabase("""
            CREATE TABLE codex_file_cache (
                file_key TEXT PRIMARY KEY, path TEXT NOT NULL, mtime_ms INTEGER NOT NULL,
                file_size INTEGER NOT NULL, tz_id TEXT NOT NULL, input_tokens INTEGER NOT NULL,
                cached_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL,
                total_tokens INTEGER NOT NULL, split_daily_json TEXT NOT NULL
            );
            CREATE TABLE chatgpt_daily_ledger (
                date TEXT PRIMARY KEY, remote_tokens INTEGER NOT NULL DEFAULT 0, local_tokens INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO codex_file_cache VALUES (
                'late.jsonl', 'sessions/late.jsonl', 10, 200, 'GMT', 180, 0, 20, 200, '{"2026-12-22|2026-12-22":200}'
            );
            INSERT INTO chatgpt_daily_ledger VALUES ('2026-12-22', 0, 200);
            PRAGMA user_version = 2;
            """)
        let service = fixture.service()
        let missing = await service.refresh(forceRemote: false, now: now)
        XCTAssertEqual(missing.chatgpt.lifetimeTokens, 200)
        try fixture.addSession("late", tokens: 200, provider: "partner")
        let restored = await service.refresh(forceRemote: false, now: now.addingTimeInterval(1))
        XCTAssertEqual(restored.chatgpt.lifetimeTokens, 200)
        let restarted = await fixture.service().refresh(forceRemote: false, now: now.addingTimeInterval(2))
        XCTAssertEqual(restarted.chatgpt.lifetimeTokens, 200)
    }

    func testFailedLedgerWriteDoesNotReportSuccessfulSyncOrThrottleRetry() async throws {
        let fixture = try makeFixture()
        let service = fixture.service()
        try fixture.signIn("fixture-a")
        let first = await service.refresh(forceRemote: true, now: now)
        XCTAssertEqual(first.chatgpt.lifetimeTokens, 120)
        try fixture.signIn("fixture-b")
        do {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_open(fixture.database.path, &db), SQLITE_OK)
            let writer = try XCTUnwrap(db)
            XCTAssertEqual(sqlite3_exec(writer, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
            defer { sqlite3_exec(writer, "ROLLBACK;", nil, nil, nil) }
            let locked = await service.refresh(forceRemote: true, now: now.addingTimeInterval(1))
            XCTAssertTrue(locked.chatgpt.isStaleCache)
            XCTAssertFalse(locked.chatgpt.statusNote?.contains("已与官网对账一致") ?? false)
            let stored = await service.cache.loadSnapshot(for: .chatgpt)
            XCTAssertEqual(stored?.lifetimeTokens, 120)
        }
        let retry = await service.refresh(forceRemote: false, now: now.addingTimeInterval(2))
        XCTAssertFalse(retry.chatgpt.isStaleCache)
        XCTAssertEqual(retry.chatgpt.lifetimeTokens, 140)
    }
}

extension UnifiedUsageTests {
    private func write(_ lines: [String], to fixture: UnifiedUsageFixture, file: String = "one") throws {
        let directory = fixture.home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(
            to: directory.appendingPathComponent(file + ".jsonl"), atomically: true, encoding: .utf8
        )
    }

    private var official: String { #"{"type":"session_meta","payload":{"model_provider":"openai"}}"# }
    private var api: String { #"{"type":"session_meta","payload":{"model_provider":"relay"}}"# }
    private var old: String {
        #"{"timestamp":"2026-12-22T17:00:00Z","type":"token_usage_record","payload":{"response_id":"old","usage":{"total_tokens":100}}}"#
    }
    private var new: String {
        #"{"timestamp":"2026-12-22T17:05:00Z","type":"token_usage_record","payload":{"response_id":"new","usage":{"total_tokens":30}}}"#
    }

    func testRetainedSessionAcceptsNewResponsesAndDoesNotReplayRestoredOnes() async throws {
        let fixture = try makeFixture()
        for (lines, total) in [([api, old], 100), ([api], 100), ([api, new], 130), ([api, old, new], 130)] {
            try write(lines, to: fixture)
            let state = await fixture.service().refresh(forceRemote: false, now: now)
            XCTAssertEqual(state.combined.lifetimeTokens, Int64(total))
            XCTAssertEqual(state.combined.cumulativeBuckets.last?.tokens, Int64(total))
        }
    }

    func testProviderSwitchKeepsPriorUsageInOriginalCategory() async throws {
        let fixture = try makeFixture()
        try write([official, old], to: fixture)
        _ = await fixture.service().refresh(forceRemote: false, now: now)
        try write([official, old, api, new], to: fixture)
        let service = fixture.service()
        let state = await service.refresh(forceRemote: false, now: now)
        XCTAssertEqual(state.chatgpt.lifetimeTokens, 130)
        let ledger = await service.cache.loadChatGPTDailyLedger()
        XCTAssertEqual(ledger["2026-12-22"]?.localTokens, 100)
        XCTAssertEqual(ledger["2026-12-22"]?.thirdPartyTokens, 30)
        try write([api, old, new], to: fixture)
        let reclassified = await fixture.service().refresh(forceRemote: false, now: now)
        XCTAssertEqual(reclassified.chatgpt.lifetimeTokens, 130)
        let corrected = await service.cache.loadChatGPTDailyLedger()
        XCTAssertEqual(corrected["2026-12-22"]?.localTokens, 0)
        XCTAssertEqual(corrected["2026-12-22"]?.thirdPartyTokens, 130)
    }

    func testCopiedResponseAcrossFilesAndRemovedLogsCountOnlyOnce() async throws {
        let fixture = try makeFixture()
        try write([api, old], to: fixture, file: "parent")
        try write([api, old, new], to: fixture, file: "child")
        let result = await fixture.service().refresh(forceRemote: false, now: now)
        XCTAssertEqual(result.chatgpt.lifetimeTokens, 130)
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent("sessions"))
        let later = await fixture.service(timeZone: TimeZone(secondsFromGMT: 28_800)!)
            .refresh(forceRemote: false, now: now)
        XCTAssertEqual(later.chatgpt.lifetimeTokens, 130)
        XCTAssertEqual(later.chatgpt.dailyBuckets.first?.date, "2026-12-23")
    }

    func testLegacyTailAndItsModernMirrorAcrossRefreshesCountOnce() async throws {
        let fixture = try makeFixture()
        let tail = #"{"timestamp":"2026-12-22T16:59:59Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100}}}}"#
        try write([api, tail], to: fixture)
        let before = await fixture.service().refresh(forceRemote: false, now: now)
        XCTAssertEqual(before.chatgpt.lifetimeTokens, 100)
        try write([api, tail, old, new], to: fixture)
        let after = await fixture.service().refresh(forceRemote: false, now: now)
        XCTAssertEqual(after.chatgpt.lifetimeTokens, 130)
    }

    func testSnapshotWriteFailureRollsBackAccountAndLedger() async throws {
        let fixture = try makeFixture()
        let service = fixture.service()
        try fixture.signIn("fixture-a")
        _ = await service.refresh(forceRemote: true, now: now)
        try fixture.seedDatabase("""
            CREATE TRIGGER fail_snapshot BEFORE UPDATE ON provider_snapshot_cache
            WHEN NEW.source = 'chatgpt' BEGIN SELECT RAISE(ABORT, 'write failed'); END;
            """)
        try fixture.signIn("fixture-b")
        let stale = await service.refresh(forceRemote: true, now: now)
        XCTAssertTrue(stale.chatgpt.isStaleCache)
        let rows = await service.cache.loadChatGPTDailyLedger()
        XCTAssertEqual(rows["2026-12-22"]?.effectiveTokens, 120)
        let sync = await service.cache.lastSync(forAccount: try XCTUnwrap(UsageIdentity.account("fixture-b")))
        XCTAssertNil(sync)
        try fixture.seedDatabase("DROP TRIGGER fail_snapshot;")
        let retried = await service.refresh(forceRemote: false, now: now.addingTimeInterval(1))
        XCTAssertEqual(retried.chatgpt.lifetimeTokens, 140)
    }
}

extension UnifiedUsageTests {
    func testUnindexedHistoricalTotalsDoNotDisappearOnRescanOfSameDay() async throws {
        let fixture = try makeFixture()
        try fixture.seedDatabase("""
            CREATE TABLE chatgpt_daily_ledger (
                date TEXT PRIMARY KEY, remote_tokens INTEGER NOT NULL DEFAULT 0,
                local_tokens INTEGER NOT NULL DEFAULT 0, third_party_tokens INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO chatgpt_daily_ledger VALUES ('2026-12-22', 0, 300, 40);
            PRAGMA user_version = 3;
            """)
        try fixture.addSession("recovered", tokens: 20)
        for _ in 0..<2 {
            let state = await fixture.service().refresh(forceRemote: false, now: now)
            XCTAssertEqual(state.chatgpt.lifetimeTokens, 340)
            XCTAssertEqual(state.chatgpt.cumulativeBuckets.last?.tokens, 340)
        }
    }
}

extension UnifiedUsageTests {
    func testLegacyReindexWithNewTimeZoneKeepsSameUTCAmount() async throws {
        let fixture = try makeFixture()
        let service = fixture.service(timeZone: TimeZone(secondsFromGMT: 28_800)!)
        let legacy = CodexCacheEntry(
            fileKey: "one.jsonl", path: "sessions/one.jsonl", mtimeMs: 1, fileSize: 10, timeZoneID: "GMT",
            summary: CodexFileSummary(
                splitDailyTokens: ["2026-12-22|2026-12-22": 100], totalTokens: 100, modelProvider: "relay"
            )
        )
        await service.cache.upsertCodexFileEntries([legacy])
        try write([api, old], to: fixture)
        let state = await service.refresh(forceRemote: false, now: now)
        XCTAssertEqual(state.chatgpt.lifetimeTokens, 100)
        XCTAssertEqual(state.chatgpt.dailyBuckets.map(\.date), ["2026-12-23"])
    }
}
