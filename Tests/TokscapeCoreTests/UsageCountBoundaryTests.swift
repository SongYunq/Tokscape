import XCTest
@testable import TokscapeCore

final class UsageCountBoundaryTests: XCTestCase {
    func testCrossSourceMergeSaturatesWithoutLosingBreakdown() {
        let agy = ProviderSnapshot(
            source: .agy, lifetimeTokens: .max, totalThreads: .max,
            dailyBuckets: [DailyBucket(date: "2026-12-21", tokens: .max)]
        )
        let gpt = ProviderSnapshot(
            source: .chatgpt, lifetimeTokens: 3, totalThreads: 1,
            dailyBuckets: [
                DailyBucket(date: "2026-12-21", tokens: 1),
                DailyBucket(date: "2026-12-22", tokens: 2)
            ]
        )
        let merged = Aggregator.merge(agy: agy, chatgpt: gpt)
        XCTAssertEqual(merged.lifetimeTokens, .max)
        XCTAssertEqual(merged.totalThreads, .max)
        XCTAssertEqual(merged.dailyBuckets.map(\.tokens), [.max, 2])
        XCTAssertEqual(merged.weeklyBuckets.map(\.tokens), [.max])
        XCTAssertEqual(merged.cumulativeBuckets.map(\.tokens), [.max, .max])
        XCTAssertEqual(merged.cumulativeBuckets.last?.chatgptTokens, 3)
    }

    func testMinimumSignedTokenCountFormatsWithoutNegatingIt() {
        XCTAssertEqual(UsageFormatters.formatExactTokens(.min), "-9,223,372,036,854,775,808")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(.min), "-92233720368.5亿")
        XCTAssertEqual(UsageFormatters.formatCompactTokens(-1234), "-1,234")
    }
}
