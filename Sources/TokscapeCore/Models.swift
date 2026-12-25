import Foundation

public enum UsageSource: String, Codable, Sendable, CaseIterable, Identifiable {
    case all
    case agy
    case chatgpt

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all:
            return "Totally"
        case .agy:
            return "Antigravity"
        case .chatgpt:
            return "ChatGPT"
        }
    }
}

public enum ActivityMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case daily
    case weekly
    case cumulative

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .daily:
            return "每天"
        case .weekly:
            return "每周"
        case .cumulative:
            return "累计总量"
        }
    }
}

public struct DailyBucket: Codable, Sendable, Equatable, Identifiable {
    public var date: String
    public var tokens: Int64
    public var agyTokens: Int64
    public var chatgptTokens: Int64

    public var id: String { date }

    public init(date: String, tokens: Int64, agyTokens: Int64 = 0, chatgptTokens: Int64 = 0) {
        self.date = date
        self.tokens = tokens
        self.agyTokens = agyTokens
        self.chatgptTokens = chatgptTokens
    }
}

public struct WeeklyBucket: Codable, Sendable, Equatable, Identifiable {
    public var startDate: String
    public var tokens: Int64
    public var agyTokens: Int64
    public var chatgptTokens: Int64

    public var id: String { startDate }

    public init(startDate: String, tokens: Int64, agyTokens: Int64 = 0, chatgptTokens: Int64 = 0) {
        self.startDate = startDate
        self.tokens = tokens
        self.agyTokens = agyTokens
        self.chatgptTokens = chatgptTokens
    }
}

public struct ModelBreakdown: Codable, Sendable, Equatable, Identifiable {
    public var model: String
    public var tokens: Int64
    public var inputTokens: Int64
    public var cacheReadTokens: Int64
    public var outputTokens: Int64
    public var steps: Int

    public var id: String { model }

    public init(
        model: String,
        tokens: Int64,
        inputTokens: Int64,
        cacheReadTokens: Int64,
        outputTokens: Int64,
        steps: Int
    ) {
        self.model = model
        self.tokens = tokens
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.steps = steps
    }
}

public struct ProviderSnapshot: Codable, Sendable, Equatable {
    public var source: UsageSource
    public var lifetimeTokens: Int64
    public var peakDailyTokens: Int64
    public var longestRunningTurnSec: Int
    public var longestStreakDays: Int
    public var currentStreakDays: Int
    public var totalThreads: Int
    public var dailyBuckets: [DailyBucket]
    public var weeklyBuckets: [WeeklyBucket]
    public var cumulativeBuckets: [DailyBucket]
    public var inputTokens: Int64?
    public var cacheReadTokens: Int64?
    public var outputTokens: Int64?
    public var topModels: [ModelBreakdown]
    public var fetchedAt: Date
    public var statsAsOf: String?
    public var statusNote: String?
    public var isStaleCache: Bool

    public init(
        source: UsageSource,
        lifetimeTokens: Int64 = 0,
        peakDailyTokens: Int64 = 0,
        longestRunningTurnSec: Int = 0,
        longestStreakDays: Int = 0,
        currentStreakDays: Int = 0,
        totalThreads: Int = 0,
        dailyBuckets: [DailyBucket] = [],
        weeklyBuckets: [WeeklyBucket] = [],
        cumulativeBuckets: [DailyBucket] = [],
        inputTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        topModels: [ModelBreakdown] = [],
        fetchedAt: Date = Date(),
        statsAsOf: String? = nil,
        statusNote: String? = nil,
        isStaleCache: Bool = false
    ) {
        self.source = source
        self.lifetimeTokens = lifetimeTokens
        self.peakDailyTokens = peakDailyTokens
        self.longestRunningTurnSec = longestRunningTurnSec
        self.longestStreakDays = longestStreakDays
        self.currentStreakDays = currentStreakDays
        self.totalThreads = totalThreads
        self.dailyBuckets = dailyBuckets
        self.weeklyBuckets = weeklyBuckets
        self.cumulativeBuckets = cumulativeBuckets
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.outputTokens = outputTokens
        self.topModels = topModels
        self.fetchedAt = fetchedAt
        self.statsAsOf = statsAsOf
        self.statusNote = statusNote
        self.isStaleCache = isStaleCache
    }

    public static func empty(source: UsageSource, statusNote: String? = nil) -> ProviderSnapshot {
        ProviderSnapshot(source: source, statusNote: statusNote)
    }

    public var todayTokens: Int64 {
        let today = DateKeyHelper.dateString(from: Date(), timeZone: .current)
        return dailyBuckets.first(where: { $0.date == today })?.tokens ?? 0
    }
}

public struct UsageDashboardState: Sendable, Equatable {
    public var combined: ProviderSnapshot
    public var agy: ProviderSnapshot
    public var chatgpt: ProviderSnapshot
    public var updatedAt: Date

    public init(
        combined: ProviderSnapshot,
        agy: ProviderSnapshot,
        chatgpt: ProviderSnapshot,
        updatedAt: Date = Date()
    ) {
        self.combined = combined
        self.agy = agy
        self.chatgpt = chatgpt
        self.updatedAt = updatedAt
    }

    public static let empty = UsageDashboardState(
        combined: .empty(source: .all),
        agy: .empty(source: .agy),
        chatgpt: .empty(source: .chatgpt),
        updatedAt: .distantPast
    )

    public func snapshot(for source: UsageSource) -> ProviderSnapshot {
        switch source {
        case .all:
            return combined
        case .agy:
            return agy
        case .chatgpt:
            return chatgpt
        }
    }
}
