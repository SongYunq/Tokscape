import Foundation

public struct ChatGPTCollector: Sendable {
    public static let profileEndpoint = URL(string: "https://chatgpt.com/backend-api/wham/profiles/me")!
    public static let minimumAutoRefreshInterval: TimeInterval = 60
    public static let remoteCacheKey = "chatgpt_remote"

    private let authFileURL: URL
    private let session: URLSession
    private let localCollector: CodexLocalCollector
    private let timeZone: TimeZone

    public static func defaultAuthFileURL() -> URL {
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"], !codexHome.isEmpty {
            return URL(fileURLWithPath: codexHome, isDirectory: true)
                .appendingPathComponent("auth.json", isDirectory: false)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json", isDirectory: false)
    }

    public init(
        authFileURL: URL = ChatGPTCollector.defaultAuthFileURL(),
        session: URLSession? = nil,
        localCollector: CodexLocalCollector = CodexLocalCollector(),
        timeZone: TimeZone = .current
    ) {
        self.authFileURL = authFileURL
        self.localCollector = localCollector
        self.timeZone = timeZone
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: config)
        }
    }

    public func collect(
        cache: UsageCacheStore,
        forceRefresh: Bool,
        now: Date = Date()
    ) async -> ProviderSnapshot {
        var existingLedger = await cache.loadChatGPTDailyLedger()
        var existingMeta = await cache.loadChatGPTLedgerMeta()

        // One-time seed migration from the raw UTC `chatgpt_remote` cache when upgrading.
        if existingLedger.isEmpty, let legacyRemote = await cache.loadSnapshot(forKey: Self.remoteCacheKey) {
            var legacyDaily: [String: Int64] = [:]
            for bucket in legacyRemote.dailyBuckets where bucket.tokens > 0 {
                legacyDaily[bucket.date, default: 0] += bucket.tokens
            }
            existingLedger = await cache.mergeChatGPTDailyLedger(remoteDaily: legacyDaily, localDailyUTC: [:])
            existingMeta = await cache.mergeChatGPTLedgerMeta(
                longestRunningTurnSec: legacyRemote.longestRunningTurnSec,
                totalThreads: legacyRemote.totalThreads,
                remoteSyncedAt: legacyRemote.isStaleCache ? nil : legacyRemote.fetchedAt,
                statsAsOf: legacyRemote.statsAsOf
            )
        }

        async let localSummary = localCollector.collect(cache: cache)
        async let remoteOutcome = fetchRemoteIfNeeded(
            existingMeta: existingMeta,
            forceRefresh: forceRefresh,
            now: now
        )

        let local = await localSummary
        let (remote, staleReason) = await remoteOutcome

        var remoteDaily: [String: Int64] = [:]
        if let remote {
            for bucket in remote.dailyBuckets where bucket.tokens > 0 {
                remoteDaily[bucket.date, default: 0] += bucket.tokens
            }
            await cache.saveSnapshot(remote, forKey: Self.remoteCacheKey)
        }

        let mergedLedger = await cache.mergeChatGPTDailyLedger(
            remoteDaily: remoteDaily,
            localDailyUTC: local.dailyTokensUTC,
            thirdPartyDailyUTC: local.thirdPartyDailyTokensUTC
        )
        let mergedMeta = await cache.mergeChatGPTLedgerMeta(
            longestRunningTurnSec: remote?.longestRunningTurnSec ?? 0,
            totalThreads: max(remote?.totalThreads ?? 0, local.sessionCount),
            remoteSyncedAt: remote?.fetchedAt,
            statsAsOf: remote?.statsAsOf
        )

        let snapshot = Self.buildSnapshotFromLedger(
            ledger: mergedLedger,
            meta: mergedMeta,
            local: local,
            staleReason: staleReason,
            now: now,
            timeZone: timeZone
        )
        await cache.saveSnapshot(snapshot)
        return snapshot
    }

    // MARK: - Local SQLite Ledger Projection (Public & Testable)

    /// Projects the permanent local UTC ledger (`chatgpt_daily_ledger`) into a zero-based display snapshot.
    /// - Remote and local high-watermarks are stored separately per UTC date to prevent double counting.
    /// - Local usage whose `localDay` differs from its `utcDay` (e.g. 00:00-07:59 in UTC+8) is conserved
    ///   and shifted into `localDay` using an independent per-UTC-day budget so totals stay exact across days.
    public static func buildSnapshotFromLedger(
        ledger: [String: ChatGPTDailyLedgerRow],
        meta: ChatGPTLedgerMeta,
        local: CodexLocalSummary,
        staleReason: String?,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ProviderSnapshot {
        guard !ledger.isEmpty else {
            return ProviderSnapshot.empty(
                source: .chatgpt,
                statusNote: staleReason ?? "未检测到本地 Codex 日志或 ChatGPT 登录凭证"
            )
        }

        var effectiveMap: [String: Int64] = [:]
        effectiveMap.reserveCapacity(ledger.count)
        var localAheadOfRemote: Int64 = 0
        var thirdPartyTotal: Int64 = 0

        for (date, row) in ledger {
            let effective = row.effectiveTokens
            if effective > 0 {
                effectiveMap[date] = effective
            }
            if row.localTokens > row.remoteTokens {
                localAheadOfRemote += (row.localTokens - row.remoteTokens)
            }
            thirdPartyTotal += row.thirdPartyTokens
        }

        guard !effectiveMap.isEmpty else {
            return ProviderSnapshot.empty(
                source: .chatgpt,
                statusNote: staleReason ?? "未检测到本地 Codex 日志或 ChatGPT 登录凭证"
            )
        }

        // Conserve and shift cross-day local usage from UTC day to local day.
        var remainingUTC = effectiveMap
        var displayedMap = effectiveMap
        for (splitKey, tokens) in local.splitDailyTokens.sorted(by: { $0.key < $1.key }) where tokens > 0 {
            guard let sep = splitKey.firstIndex(of: "|") else { continue }
            let utcDay = String(splitKey[..<sep])
            let localDay = String(splitKey[splitKey.index(after: sep)...])
            guard utcDay != localDay else { continue }

            let budget = remainingUTC[utcDay] ?? 0
            let spill = min(budget, tokens)
            if spill > 0 {
                remainingUTC[utcDay] = budget - spill
                let updatedUTC = (displayedMap[utcDay] ?? 0) - spill
                if updatedUTC > 0 {
                    displayedMap[utcDay] = updatedUTC
                } else {
                    displayedMap.removeValue(forKey: utcDay)
                }
                displayedMap[localDay, default: 0] += spill
            }
        }

        let dailyBuckets = displayedMap
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .map { DailyBucket(date: $0.key, tokens: $0.value, agyTokens: 0, chatgptTokens: $0.value) }

        let lifetimeTokens = dailyBuckets.reduce(Int64(0)) { $0 + $1.tokens }
        let peakDailyTokens = dailyBuckets.map(\.tokens).max() ?? 0
        let weeklyBuckets = Aggregator.computeWeeklyBuckets(from: dailyBuckets)
        let cumulativeBuckets = Aggregator.computeCumulativeBuckets(from: dailyBuckets)

        let (longestStreak, currentStreak) = Aggregator.computeStreaks(
            activeDates: dailyBuckets.map(\.date),
            referenceDate: now,
            timeZone: timeZone
        )
        let totalThreads = max(meta.totalThreads, local.sessionCount)

        let statusNote: String?
        let isStale: Bool
        if let staleReason {
            statusNote = "\(staleReason)（当前展示本地账本）"
            isStale = true
        } else if localAheadOfRemote > 0 && thirdPartyTotal > 0 {
            statusNote = "本地账本 · 官网已核实（本地领先 +\(UsageFormatters.formatCompactTokens(localAheadOfRemote)) · 含第三方 API \(UsageFormatters.formatCompactTokens(thirdPartyTotal))）"
            isStale = false
        } else if localAheadOfRemote > 0 {
            statusNote = "本地账本 · 官网已核实（本地实时领先 +\(UsageFormatters.formatCompactTokens(localAheadOfRemote))）"
            isStale = false
        } else if thirdPartyTotal > 0 && meta.lastRemoteSyncAt != nil {
            statusNote = "本地账本 · 已与官网对账（含第三方 API +\(UsageFormatters.formatCompactTokens(thirdPartyTotal))）"
            isStale = false
        } else if meta.lastRemoteSyncAt != nil {
            statusNote = "本地账本 · 已与官网对账一致"
            isStale = false
        } else {
            statusNote = "本地账本（仅本机 Codex 日志）"
            isStale = false
        }

        return ProviderSnapshot(
            source: .chatgpt,
            lifetimeTokens: lifetimeTokens,
            peakDailyTokens: peakDailyTokens,
            longestRunningTurnSec: meta.longestRunningTurnSec,
            longestStreakDays: longestStreak,
            currentStreakDays: currentStreak,
            totalThreads: totalThreads,
            dailyBuckets: dailyBuckets,
            weeklyBuckets: weeklyBuckets,
            cumulativeBuckets: cumulativeBuckets,
            inputTokens: nil,
            cacheReadTokens: nil,
            outputTokens: nil,
            topModels: [],
            fetchedAt: meta.lastRemoteSyncAt ?? now,
            statsAsOf: meta.lastStatsAsOf,
            statusNote: statusNote,
            isStaleCache: isStale
        )
    }

    // MARK: - Public Fixture Decoder (Testable)

    public static func decodeProfileResponse(data: Data, fetchedAt: Date = Date()) throws -> ProviderSnapshot {
        let payload = try JSONDecoder().decode(WhamProfileResponse.self, from: data)
        let stats = payload.stats

        let dailyBuckets = (stats.dailyUsageBuckets ?? [])
            .map { DailyBucket(date: $0.startDate, tokens: $0.tokens, agyTokens: 0, chatgptTokens: $0.tokens) }
            .sorted { $0.date < $1.date }

        let weeklyBuckets = (stats.weeklyUsageBuckets ?? [])
            .map { WeeklyBucket(startDate: $0.startDate, tokens: $0.tokens, agyTokens: 0, chatgptTokens: $0.tokens) }
            .sorted { $0.startDate < $1.startDate }

        let cumulativeBuckets: [DailyBucket]
        if let rawCumulative = stats.cumulativeDailyUsageBuckets, !rawCumulative.isEmpty {
            cumulativeBuckets = rawCumulative
                .map { DailyBucket(date: $0.startDate, tokens: $0.tokens, agyTokens: 0, chatgptTokens: $0.tokens) }
                .sorted { $0.date < $1.date }
        } else {
            var running: Int64 = 0
            cumulativeBuckets = dailyBuckets.map { bucket in
                running += bucket.tokens
                return DailyBucket(date: bucket.date, tokens: running, agyTokens: 0, chatgptTokens: running)
            }
        }

        let computedPeak = dailyBuckets.map(\.tokens).max() ?? 0
        let lifetime = stats.lifetimeTokens ?? cumulativeBuckets.last?.tokens ?? dailyBuckets.reduce(0) { $0 + $1.tokens }

        return ProviderSnapshot(
            source: .chatgpt,
            lifetimeTokens: lifetime,
            peakDailyTokens: max(stats.peakDailyTokens ?? 0, computedPeak),
            longestRunningTurnSec: stats.longestRunningTurnSec ?? 0,
            longestStreakDays: stats.longestStreakDays ?? 0,
            currentStreakDays: stats.currentStreakDays ?? 0,
            totalThreads: stats.totalThreads ?? 0,
            dailyBuckets: dailyBuckets,
            weeklyBuckets: weeklyBuckets,
            cumulativeBuckets: cumulativeBuckets,
            inputTokens: nil,
            cacheReadTokens: nil,
            outputTokens: nil,
            topModels: [],
            fetchedAt: fetchedAt,
            statsAsOf: payload.metadata?.statsAsOf,
            statusNote: nil,
            isStaleCache: false
        )
    }

    // MARK: - Private Remote Fetch

    private func fetchRemoteIfNeeded(
        existingMeta: ChatGPTLedgerMeta,
        forceRefresh: Bool,
        now: Date
    ) async -> (ProviderSnapshot?, String?) {
        if !forceRefresh,
           let lastSync = existingMeta.lastRemoteSyncAt,
           now.timeIntervalSince(lastSync) < Self.minimumAutoRefreshInterval {
            return (nil, nil)
        }

        guard let credentials = loadCredentials() else {
            return (nil, "未检测到 ~/.codex/auth.json 登录凭证")
        }

        var request = URLRequest(url: Self.profileEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        request.setValue("Codex Desktop", forHTTPHeaderField: "originator")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (nil, "网络响应异常")
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                return (nil, "ChatGPT 登录凭证已过期，请打开 Codex 客户端刷新登录")
            }

            guard (200...299).contains(http.statusCode) else {
                return (nil, "接口请求失败（HTTP \(http.statusCode)）")
            }

            let snapshot = try Self.decodeProfileResponse(data: data, fetchedAt: now)
            return (snapshot, nil)
        } catch is DecodingError {
            return (nil, "ChatGPT 接口返回字段格式发生变化")
        } catch {
            return (nil, "无法连接 ChatGPT 用量服务")
        }
    }

    private struct Credentials {
        let accessToken: String
        let accountID: String
    }

    private func loadCredentials() -> Credentials? {
        guard let data = try? Data(contentsOf: authFileURL),
              let auth = try? JSONDecoder().decode(CodexAuthFile.self, from: data),
              let tokens = auth.tokens,
              let accessToken = tokens.accessToken, !accessToken.isEmpty,
              let accountID = tokens.accountID, !accountID.isEmpty
        else {
            return nil
        }
        return Credentials(accessToken: accessToken, accountID: accountID)
    }

    private struct CodexAuthFile: Decodable {
        let tokens: CodexTokens?
    }

    private struct CodexTokens: Decodable {
        let accessToken: String?
        let accountID: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case accountID = "account_id"
        }
    }

    private struct WhamProfileResponse: Decodable {
        let stats: WhamStats
        let metadata: WhamMetadata?
    }

    private struct WhamMetadata: Decodable {
        let statsAsOf: String?

        enum CodingKeys: String, CodingKey {
            case statsAsOf = "stats_as_of"
        }
    }

    private struct WhamBucket: Decodable {
        let startDate: String
        let tokens: Int64

        enum CodingKeys: String, CodingKey {
            case startDate = "start_date"
            case tokens
        }
    }

    private struct WhamStats: Decodable {
        let lifetimeTokens: Int64?
        let peakDailyTokens: Int64?
        let currentStreakDays: Int?
        let longestStreakDays: Int?
        let totalThreads: Int?
        let longestRunningTurnSec: Int?
        let dailyUsageBuckets: [WhamBucket]?
        let weeklyUsageBuckets: [WhamBucket]?
        let cumulativeDailyUsageBuckets: [WhamBucket]?

        enum CodingKeys: String, CodingKey {
            case lifetimeTokens = "lifetime_tokens"
            case peakDailyTokens = "peak_daily_tokens"
            case currentStreakDays = "current_streak_days"
            case longestStreakDays = "longest_streak_days"
            case totalThreads = "total_threads"
            case longestRunningTurnSec = "longest_running_turn_sec"
            case dailyUsageBuckets = "daily_usage_buckets"
            case weeklyUsageBuckets = "weekly_usage_buckets"
            case cumulativeDailyUsageBuckets = "cumulative_daily_usage_buckets"
        }
    }
}
