import Foundation
import XCTest
@testable import TokscapeCore

final class CodexTranscriptFastScannerTests: XCTestCase {
    private func scan(_ lines: String, offset: Int = 0) -> CodexFileSummary {
        CodexTranscriptFastScanner.scan(data: Data(lines.utf8), timeZone: TimeZone(secondsFromGMT: offset)!)
    }

    func testUsageAttributionIsPerCallAndDoesNotStoreRawIdentity() throws {
        let summary = scan("""
        {"type":"session_meta","payload":{"model_provider":"OpenAI","auth_mode":"chatgpt","account_id":"first-account"}}
        {"timestamp":"2026-12-20T01:00:00Z","type":"token_usage_record","payload":{"response_id":"first-response","usage":{"total_tokens":100}}}
        {"timestamp":"2026-12-20T01:01:00Z","type":"token_usage_record","payload":{"auth_mode":"api_key","usage":{"total_tokens":20}}}
        {"timestamp":"2026-12-20T01:02:00Z","type":"token_usage_record","payload":{"provider_id":" Akile ","usage":{"total_tokens":30}}}
        {"timestamp":"2026-12-20T01:03:00Z","type":"token_usage_record","payload":{"chatgpt_account_id":"other-account","usage":{"total_tokens":40}}}
        {"timestamp":"2026-12-20T01:04:00Z","type":"token_usage_record","payload":{"usage":{"total_tokens":50}}}
        {"type":"session_meta","payload":{"provider_id":"openai","auth_mode":"ApiKey"}}
        {"timestamp":"2026-12-20T01:05:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":60}}}}
        {"type":"session_meta","payload":{"model_provider":"relay"}}
        {"timestamp":"2026-12-20T01:06:00Z","type":"token_usage_record","payload":{"model_provider":"OpenAI","usage":{"total_tokens":70}}}
        """)
        let events = try XCTUnwrap(summary.events)
        XCTAssertEqual(events.map(\.provider), ["openai", "openai", "akile", "openai", "openai", "openai", "openai"])
        XCTAssertEqual(events.map(\.isAPI), [false, true, true, false, false, true, false])
        let first = UsageIdentity.account("first-account")
        XCTAssertEqual(events.map(\.accountKey), [first, nil, nil, UsageIdentity.account("other-account"), first, nil, nil])
        XCTAssertEqual(events.first?.id, "r:" + UsageIdentity.digest("first-response"))
        XCTAssertEqual(summary.totalTokens, 370)
        let saved = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        XCTAssertFalse(saved.contains("first-response"))
        XCTAssertFalse(saved.contains("first-account"))
        XCTAssertFalse(saved.contains("other-account"))
    }

    func testMixedRecordsPairMirrorsOnceAndKeepLaterLegacyCalls() throws {
        let result = scan("""
        {"timestamp":"2026-12-20T00:00:00Z","type":"token_usage_record","payload":{"response_id":"first","usage":{"total_tokens":100}}}
        {"timestamp":"2026-12-20T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":100},"last_token_usage":{"total_tokens":100}}}}
        {"timestamp":"2026-12-20T00:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":100},"last_token_usage":{"total_tokens":100}}}}
        {"timestamp":"2026-12-20T00:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":130},"last_token_usage":{"total_tokens":30}}}}
        {"timestamp":"2026-12-20T00:00:04Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":50}}}}
        {"timestamp":"2026-12-20T00:00:05Z","type":"token_usage_record","payload":{"response_id":"second","usage":{"total_tokens":50}}}
        {"timestamp":"2026-12-20T00:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":50}}}}
        """)
        let events = try XCTUnwrap(result.events)
        XCTAssertEqual(events.map(\.total), [100, 30, 50, 50])
        XCTAssertEqual(events.map { $0.id.hasPrefix("r:") }, [true, false, true, false])
        XCTAssertEqual(result.totalTokens, 230)
    }

    func testMissingCumulativeValuesPreserveIndependentCallsAndStableLocalIDs() throws {
        let raw = """
        {"timestamp":"2026-12-20T17:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":30,"output_tokens":5}}}}
        {"timestamp":"2026-12-20T17:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":30,"output_tokens":5}}}}
        {"timestamp":"2026-12-20T17:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{},"last_token_usage":{"total_tokens":45}}}}
        """
        let first = scan(raw)
        let second = scan(raw, offset: 28_800)
        let events = try XCTUnwrap(first.events)
        XCTAssertEqual(Set(events.map(\.id)).count, 3)
        XCTAssertTrue(events.allSatisfy { $0.id.hasPrefix("l:") })
        XCTAssertEqual(events, second.events)
        XCTAssertEqual(first.totalTokens, 115)
        XCTAssertEqual(first.splitDailyTokens, ["2026-12-20|2026-12-20": 115])
        XCTAssertEqual(second.splitDailyTokens, ["2026-12-20|2026-12-21": 115])
    }

    func testInvalidOrEmptyCountDoesNotBlockValidRetryOrLegacyFallback() throws {
        let result = scan("""
        {"timestamp":"2026-12-20T00:00:00Z","type":"token_usage_record","payload":{"response_id":"a","usage":{}}}
        {"timestamp":"2026-12-20T00:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":20}}}}
        {"timestamp":"2026-12-20T00:00:02Z","type":"token_usage_record","payload":{"response_id":"b","usage":{"input_tokens":9223372036854775807,"output_tokens":1}}}
        {"timestamp":"2026-12-20T00:00:03Z","type":"token_usage_record","payload":{"response_id":"b","usage":{"input_tokens":20,"cached_input_tokens":10,"output_tokens":5}}}
        {"timestamp":"2026-12-20T00:00:04Z","type":"token_usage_record","payload":{"response_id":"b","usage":{"total_tokens":25}}}
        {"timestamp":"2026-12-20T00:00:05Z","type":"token_usage_record","payload":{"usage":{"total_tokens":-1}}}
        """)
        XCTAssertEqual(result.totalTokens, 45)
        XCTAssertEqual(result.inputTokens, 20)
        XCTAssertEqual(result.cachedInputTokens, 10)
        XCTAssertEqual(result.outputTokens, 5)
        XCTAssertEqual(try XCTUnwrap(result.events).map(\.total), [20, 25])
    }
}
