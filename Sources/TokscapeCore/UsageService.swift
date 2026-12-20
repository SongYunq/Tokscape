import Foundation

public final class UsageService: Sendable {
    public let cache: UsageCacheStore
    public let agyCollector: AGYCollector
    public let chatgptCollector: ChatGPTCollector

    public init(
        cache: UsageCacheStore = UsageCacheStore(),
        agyCollector: AGYCollector = AGYCollector(),
        chatgptCollector: ChatGPTCollector = ChatGPTCollector()
    ) {
        self.cache = cache
        self.agyCollector = agyCollector
        self.chatgptCollector = chatgptCollector
    }

    public func loadCachedDashboard(now: Date = Date()) async -> UsageDashboardState? {
        async let cachedAGY = cache.loadSnapshot(for: .agy)
        async let cachedGPT = cache.loadSnapshot(for: .chatgpt)

        let agy = await cachedAGY
        let gpt = await cachedGPT
        guard agy != nil || gpt != nil else { return nil }

        let resolvedAGY = agy ?? .empty(source: .agy)
        let resolvedGPT = gpt ?? .empty(source: .chatgpt)
        let combined = Aggregator.merge(agy: resolvedAGY, chatgpt: resolvedGPT, referenceDate: now)
        return UsageDashboardState(
            combined: combined,
            agy: resolvedAGY,
            chatgpt: resolvedGPT,
            updatedAt: max(resolvedAGY.fetchedAt, resolvedGPT.fetchedAt)
        )
    }

    public func refresh(forceRemote: Bool, now: Date = Date()) async -> UsageDashboardState {
        async let agyTask = agyCollector.collect(cache: cache, referenceDate: now)
        async let gptTask = chatgptCollector.collect(cache: cache, forceRefresh: forceRemote, now: now)

        let (agy, gpt) = await (agyTask, gptTask)
        let combined = Aggregator.merge(agy: agy, chatgpt: gpt, referenceDate: now)
        return UsageDashboardState(
            combined: combined,
            agy: agy,
            chatgpt: gpt,
            updatedAt: now
        )
    }
}
