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
        async let remoteOutcome = fetchOrLoadRemote(cache: cache, forceRefresh: forceRefresh, now: now)
        async let localSummary = localCollector.collect(cache: cache)

        let (remote, staleReason) = await remoteOutcome
        let local = await localSummary

        let reconciled = Self.reconcile(
            remote: remote,
            local: local,
            staleReason: staleReason,
            now: now,
            timeZone: timeZone
        )
        await cache.saveSnapshot(reconciled)
        return reconciled
    }

    // MARK: - Dual Reconciliation Engine (Public & Testable)

    /// Reconciles the remote ChatGPT profile snapshot (UTC, multi-device: web/cloud/DOT)
    /// with local Codex JSONL logs (real-time, zero lag).
    /// - Remote always wins whenever `remote >= local` on a given UTC day.
    /// - Local fills in any UTC day where `local > remote` (lag compensation).
    /// - Local usage belonging to `localToday` but falling on the previous UTC day is
    ///   conserved and shifted into `localToday` so early-morning activity lights up today.
    public static func reconcile(
        remote: ProviderSnapshot?,
        local: CodexLocalSummary,
        staleReason: String?,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ProviderSnapshot {
        // Case 1: No remote snapshot available yet; fall back to local Codex logs if present.
        guard let remote else {
            if local.totalTokens > 0 {
                var localDailyMap: [String: Int64] = [:]
                for (splitKey, tokens) in local.splitDailyTokens where tokens > 0 {
                    if let sep = splitKey.firstIndex(of: "|") {
                        let localDay = String(splitKey[splitKey.index(after: sep)...])
                        localDailyMap[localDay, default: 0] += tokens
                    }
                }
                var snap = Aggregator.buildSingleSourceSnapshot(
                    source: .chatgpt,
                    lifetimeTokens: local.totalTokens,
                    dailyMap: localDailyMap,
                    longestRunningTurnSec: 0,
                    totalThreads: local.sessionCount,
                    fetchedAt: now,
                    referenceDate: now,
                    timeZone: timeZone,
                    statusNote: "\(staleReason ?? "未连接官网")（当前仅展示本机 Codex 日志）"
                )
                snap.isStaleCache = true
                return snap
            }
            return ProviderSnapshot.empty(
                source: .chatgpt,
                statusNote: staleReason ?? "未检测到 ~/.codex/auth.json 登录凭证"
            )
        }

        // Case 2: Reconcile remote (base) with local Codex summary.
        var remoteMap: [String: Int64] = [:]
        remoteMap.reserveCapacity(remote.dailyBuckets.count)
        for bucket in remote.dailyBuckets where bucket.tokens > 0 {
            remoteMap[bucket.date, default: 0] += bucket.tokens
        }

        let allUTCDays = Set(remoteMap.keys).union(local.dailyTokensUTC.keys)
        var effectiveMap: [String: Int64] = [:]
        effectiveMap.reserveCapacity(allUTCDays.count + 1)

        var compensation: Int64 = 0
        for day in allUTCDays {
            let r = remoteMap[day] ?? 0
            let l = local.dailyTokensUTC[day] ?? 0
            if l > r {
                effectiveMap[day] = l
                compensation += (l - r)
            } else if r > 0 {
                effectiveMap[day] = r
            }
        }

        // Conserve and shift local usage that falls in localToday while its UTC date is earlier.
        let localToday = DateKeyHelper.dateString(from: now, timeZone: timeZone)
        for (splitKey, tokens) in local.splitDailyTokens where tokens > 0 {
            guard let sep = splitKey.firstIndex(of: "|") else { continue }
            let utcDay = String(splitKey[..<sep])
            let localDay = String(splitKey[splitKey.index(after: sep)...])
            if localDay == localToday && utcDay != localToday {
                let available = effectiveMap[utcDay] ?? 0
                let spill = min(available, tokens)
                if spill > 0 {
                    let remain = available - spill
                    if remain > 0 {
                        effectiveMap[utcDay] = remain
                    } else {
                        effectiveMap.removeValue(forKey: utcDay)
                    }
                    effectiveMap[localToday, default: 0] += spill
                }
            }
        }

        let dailyBuckets = effectiveMap
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }
            .map { DailyBucket(date: $0.key, tokens: $0.value, agyTokens: 0, chatgptTokens: $0.value) }

        let dailySum = dailyBuckets.reduce(Int64(0)) { $0 + $1.tokens }
        let lifetimeTokens = max(remote.lifetimeTokens + compensation, dailySum)
        let peakDailyTokens = max(remote.peakDailyTokens, dailyBuckets.map(\.tokens).max() ?? 0)
        let weeklyBuckets = Aggregator.computeWeeklyBuckets(from: dailyBuckets)

        let baseOffset = max(Int64(0), lifetimeTokens - dailySum)
        var running: Int64 = baseOffset
        let cumulativeBuckets = dailyBuckets.map { bucket -> DailyBucket in
            running += bucket.tokens
            return DailyBucket(date: bucket.date, tokens: running, agyTokens: 0, chatgptTokens: running)
        }

        let (calcLongest, calcCurrent) = Aggregator.computeStreaks(
            activeDates: dailyBuckets.map(\.date),
            referenceDate: now,
            timeZone: timeZone
        )
        let longestStreak = max(remote.longestStreakDays, calcLongest)
        let currentStreak = max(remote.currentStreakDays, calcCurrent)
        let totalThreads = max(remote.totalThreads, local.sessionCount)

        let statusNote: String?
        let isStale: Bool
        if let staleReason {
            if compensation > 0 {
                statusNote = "\(staleReason)（已结合本地日志补齐 +\(UsageFormatters.formatCompactTokens(compensation))）"
            } else {
                statusNote = "\(staleReason)（当前展示本地缓存）"
            }
            isStale = true
        } else if compensation > 0 {
            statusNote = "官网 + 本地双校验（本地补齐延迟 +\(UsageFormatters.formatCompactTokens(compensation))）"
            isStale = false
        } else if local.sessionCount > 0 {
            statusNote = "官网 + 本地双校验一致"
            isStale = false
        } else {
            statusNote = nil
            isStale = false
        }

        return ProviderSnapshot(
            source: .chatgpt,
            lifetimeTokens: lifetimeTokens,
            peakDailyTokens: peakDailyTokens,
            longestRunningTurnSec: remote.longestRunningTurnSec,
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
            fetchedAt: remote.fetchedAt,
            statsAsOf: remote.statsAsOf,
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

    private func fetchOrLoadRemote(
        cache: UsageCacheStore,
        forceRefresh: Bool,
        now: Date
    ) async -> (ProviderSnapshot?, String?) {
        var cachedRemote = await cache.loadSnapshot(forKey: Self.remoteCacheKey)
        if cachedRemote == nil {
            cachedRemote = await cache.loadSnapshot(for: .chatgpt)
        }

        if !forceRefresh,
           let cachedRemote,
           !cachedRemote.isStaleCache,
           now.timeIntervalSince(cachedRemote.fetchedAt) < Self.minimumAutoRefreshInterval {
            return (cachedRemote, nil)
        }

        guard let credentials = loadCredentials() else {
            return (cachedRemote, "未检测到 ~/.codex/auth.json 登录凭证")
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
                return (cachedRemote, "网络响应异常")
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                return (cachedRemote, "ChatGPT 登录凭证已过期，请打开 Codex 客户端刷新登录")
            }

            guard (200...299).contains(http.statusCode) else {
                return (cachedRemote, "接口请求失败（HTTP \(http.statusCode)）")
            }

            let snapshot = try Self.decodeProfileResponse(data: data, fetchedAt: now)
            await cache.saveSnapshot(snapshot, forKey: Self.remoteCacheKey)
            return (snapshot, nil)
        } catch is DecodingError {
            return (cachedRemote, "ChatGPT 接口返回字段格式发生变化")
        } catch {
            return (cachedRemote, "无法连接 ChatGPT 用量服务")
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
