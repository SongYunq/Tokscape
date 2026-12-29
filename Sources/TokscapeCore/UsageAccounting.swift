import CryptoKit
import Foundation

enum UsageMath {
    // Reject implausible individual JSON counters before they can poison a permanent ledger.
    static func isValidCount(_ value: Int64) -> Bool {
        (0...9_007_199_254_740_991).contains(value)
    }

    static func add(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? .max : sum
    }
}

enum UsageIdentity {
    static func digest(_ raw: String) -> String {
        Data(SHA256.hash(data: Data(raw.utf8))).base64EncodedString()
    }

    static func account(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return digest("account:" + value)
    }
}

// Only metering data and opaque identities survive a rescan. No transcript or credentials.
struct CodexUsageEvent: Codable, Sendable, Equatable {
    var id: String
    var timestamp: TimeInterval
    var input: Int64
    var cached: Int64
    var output: Int64
    var total: Int64
    var provider: String
    var isAPI: Bool
    var accountKey: String?

    var isValid: Bool {
        (-62_167_219_200..<253_402_300_800).contains(timestamp) && total > 0 &&
            UsageMath.isValidCount(total) && UsageMath.isValidCount(input) &&
            UsageMath.isValidCount(cached) && UsageMath.isValidCount(output)
    }
}

struct AccountUsage: Codable, Sendable, Equatable {
    var daily: [String: Int64] = [:]
    var threads = 0
    var syncedAt: Date?

    mutating func merge(_ profile: ProviderSnapshot) {
        for bucket in profile.dailyBuckets where bucket.tokens > 0 {
            daily[bucket.date] = max(daily[bucket.date] ?? 0, bucket.tokens)
        }
        threads = max(threads, profile.totalThreads)
        if !profile.isStaleCache {
            syncedAt = max(syncedAt ?? .distantPast, profile.fetchedAt)
        }
    }
}

struct UsageReconciliation {
    var ledger: [String: ChatGPTDailyLedgerRow]
    var meta: ChatGPTLedgerMeta

    init(previous: [String: ChatGPTDailyLedgerRow], meta: ChatGPTLedgerMeta,
         accounts: [String: AccountUsage], local: CodexLocalSummary, remote: ProviderSnapshot?) {
        ledger = previous
        self.meta = meta
        var remoteDays: [String: Int64] = [:]
        var matchedDays: [String: Int64] = [:]
        var threads = 0

        // Reconcile overlapping records within each known account before combining accounts.
        for key in Set(accounts.keys).union(local.accounts.keys) {
            let cloud = accounts[key] ?? AccountUsage()
            let device = local.accounts[key] ?? AccountUsage()
            threads = Int(UsageMath.add(Int64(threads), Int64(max(cloud.threads, device.threads))))
            for day in Set(cloud.daily.keys).union(device.daily.keys) {
                let fromCloud = cloud.daily[day] ?? 0
                let fromDevice = device.daily[day] ?? 0
                remoteDays[day] = UsageMath.add(remoteDays[day] ?? 0, fromCloud)
                matchedDays[day] = UsageMath.add(matchedDays[day] ?? 0, max(fromCloud, fromDevice))
            }
        }

        let dates = Set(remoteDays.keys).union(local.dailyTokensUTC.keys).union(local.thirdPartyDailyTokensUTC.keys)
        for day in dates {
            var row = previous[day] ?? ChatGPTDailyLedgerRow(date: day)
            // Legacy remote totals have no account attribution. Treat them as a floor, never a new account.
            row.remoteTokens = max(row.remoteTokens, remoteDays[day] ?? 0)
            if local.dailyTokensUTC[day] != nil || local.thirdPartyDailyTokensUTC[day] != nil {
                // Retained file histories include deleted sessions. Replace both categories together
                // so correcting an attribution never leaves the same event in two columns.
                row.localTokens = local.dailyTokensUTC[day] ?? 0
                row.thirdPartyTokens = local.thirdPartyDailyTokensUTC[day] ?? 0
                row.reconciledTokens = matchedDays[day] ?? 0
            }
            ledger[day] = row
        }

        let officialCount = max(threads, local.sessionCount - local.apiSessionCount)
        let total = UsageMath.add(Int64(officialCount), Int64(local.apiSessionCount))
        self.meta.totalThreads = max(meta.totalThreads, Int(total))
        if let remote {
            self.meta.longestRunningTurnSec = max(meta.longestRunningTurnSec, remote.longestRunningTurnSec)
            if !remote.isStaleCache, remote.fetchedAt >= (meta.lastRemoteSyncAt ?? .distantPast) {
                self.meta.lastRemoteSyncAt = remote.fetchedAt
                self.meta.lastStatsAsOf = remote.statsAsOf ?? meta.lastStatsAsOf
            }
        }
    }
}
