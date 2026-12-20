import Foundation

public struct ChatGPTCollector: Sendable {
    public static let profileEndpoint = URL(string: "https://chatgpt.com/backend-api/wham/profiles/me")!
    public static let minimumAutoRefreshInterval: TimeInterval = 60

    private let authFileURL: URL
    private let session: URLSession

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
        session: URLSession? = nil
    ) {
        self.authFileURL = authFileURL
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
        let cached = await cache.loadSnapshot(for: .chatgpt)

        if !forceRefresh, let cached, now.timeIntervalSince(cached.fetchedAt) < Self.minimumAutoRefreshInterval {
            return cached
        }

        guard let credentials = loadCredentials() else {
            return fallback(
                cached: cached,
                reason: "未检测到 ~/.codex/auth.json 登录凭证"
            )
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
                return fallback(cached: cached, reason: "网络响应异常")
            }

            if http.statusCode == 401 || http.statusCode == 403 {
                return fallback(
                    cached: cached,
                    reason: "ChatGPT 登录凭证已过期，请打开 Codex 客户端刷新登录"
                )
            }

            guard (200...299).contains(http.statusCode) else {
                return fallback(
                    cached: cached,
                    reason: "接口请求失败（HTTP \(http.statusCode)）"
                )
            }

            let snapshot = try Self.decodeProfileResponse(data: data, fetchedAt: now)
            await cache.saveSnapshot(snapshot)
            return snapshot
        } catch is DecodingError {
            return fallback(cached: cached, reason: "ChatGPT 接口返回字段格式发生变化")
        } catch {
            return fallback(cached: cached, reason: "无法连接 ChatGPT 用量服务")
        }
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

    // MARK: - Private Helpers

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

    private func fallback(cached: ProviderSnapshot?, reason: String) -> ProviderSnapshot {
        if var cached {
            cached.isStaleCache = true
            cached.statusNote = "\(reason)（当前展示本地缓存）"
            return cached
        }
        return ProviderSnapshot.empty(source: .chatgpt, statusNote: reason)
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
