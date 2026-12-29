import Foundation

public enum Aggregator {
    public static func buildSingleSourceSnapshot(
        source: UsageSource,
        lifetimeTokens: Int64,
        dailyMap: [String: Int64],
        longestRunningTurnSec: Int,
        totalThreads: Int,
        inputTokens: Int64? = nil,
        cacheReadTokens: Int64? = nil,
        outputTokens: Int64? = nil,
        topModels: [ModelBreakdown] = [],
        fetchedAt: Date = Date(),
        referenceDate: Date = Date(),
        timeZone: TimeZone = .current,
        statusNote: String? = nil
    ) -> ProviderSnapshot {
        let sortedDays = dailyMap
            .filter { $0.value > 0 }
            .sorted { $0.key < $1.key }

        let dailyBuckets: [DailyBucket] = sortedDays.map { date, tokens in
            DailyBucket(
                date: date,
                tokens: tokens,
                agyTokens: source == .agy ? tokens : 0,
                chatgptTokens: source == .chatgpt ? tokens : 0
            )
        }

        let weeklyBuckets = computeWeeklyBuckets(from: dailyBuckets)
        let cumulativeBuckets = computeCumulativeBuckets(from: dailyBuckets)
        let peak = dailyBuckets.map(\.tokens).max() ?? 0
        let (longestStreak, currentStreak) = computeStreaks(
            activeDates: sortedDays.map(\.key),
            referenceDate: referenceDate,
            timeZone: timeZone
        )

        return ProviderSnapshot(
            source: source,
            lifetimeTokens: lifetimeTokens,
            peakDailyTokens: peak,
            longestRunningTurnSec: longestRunningTurnSec,
            longestStreakDays: longestStreak,
            currentStreakDays: currentStreak,
            totalThreads: totalThreads,
            dailyBuckets: dailyBuckets,
            weeklyBuckets: weeklyBuckets,
            cumulativeBuckets: cumulativeBuckets,
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens,
            outputTokens: outputTokens,
            topModels: topModels,
            fetchedAt: fetchedAt,
            statsAsOf: nil,
            statusNote: statusNote,
            isStaleCache: false
        )
    }

    public static func merge(
        agy: ProviderSnapshot,
        chatgpt: ProviderSnapshot,
        referenceDate: Date = Date(),
        timeZone: TimeZone = .current
    ) -> ProviderSnapshot {
        var byDate: [String: (agy: Int64, gpt: Int64)] = [:]

        for bucket in agy.dailyBuckets where bucket.tokens > 0 {
            var entry = byDate[bucket.date] ?? (0, 0)
            entry.agy = UsageMath.add(entry.agy, bucket.tokens)
            byDate[bucket.date] = entry
        }

        for bucket in chatgpt.dailyBuckets where bucket.tokens > 0 {
            var entry = byDate[bucket.date] ?? (0, 0)
            entry.gpt = UsageMath.add(entry.gpt, bucket.tokens)
            byDate[bucket.date] = entry
        }

        let mergedDaily: [DailyBucket] = byDate
            .sorted { $0.key < $1.key }
            .map { date, pair in
                DailyBucket(
                    date: date,
                    tokens: UsageMath.add(pair.agy, pair.gpt),
                    agyTokens: pair.agy,
                    chatgptTokens: pair.gpt
                )
            }

        let mergedWeekly = computeWeeklyBuckets(from: mergedDaily)
        let mergedCumulative = computeCumulativeBuckets(from: mergedDaily)

        let mergedPeak = max(
            mergedDaily.map(\.tokens).max() ?? 0,
            agy.peakDailyTokens,
            chatgpt.peakDailyTokens
        )

        let (longestStreak, currentStreak) = computeStreaks(
            activeDates: mergedDaily.map(\.date),
            referenceDate: referenceDate,
            timeZone: timeZone
        )

        let lifetime = UsageMath.add(agy.lifetimeTokens, chatgpt.lifetimeTokens)
        let longestTurn = max(agy.longestRunningTurnSec, chatgpt.longestRunningTurnSec)
        let totalThreads = Int(UsageMath.add(Int64(agy.totalThreads), Int64(chatgpt.totalThreads)))

        var notes: [String] = []
        if chatgpt.isStaleCache {
            notes.append("ChatGPT 显示缓存数据")
        } else if let note = chatgpt.statusNote, chatgpt.lifetimeTokens == 0 {
            notes.append(note)
        }
        if agy.lifetimeTokens == 0, let note = agy.statusNote {
            notes.append(note)
        }

        return ProviderSnapshot(
            source: .all,
            lifetimeTokens: lifetime,
            peakDailyTokens: mergedPeak,
            longestRunningTurnSec: longestTurn,
            longestStreakDays: max(longestStreak, agy.longestStreakDays, chatgpt.longestStreakDays),
            currentStreakDays: currentStreak,
            totalThreads: totalThreads,
            dailyBuckets: mergedDaily,
            weeklyBuckets: mergedWeekly,
            cumulativeBuckets: mergedCumulative,
            inputTokens: agy.inputTokens,
            cacheReadTokens: agy.cacheReadTokens,
            outputTokens: agy.outputTokens,
            topModels: agy.topModels,
            fetchedAt: max(agy.fetchedAt, chatgpt.fetchedAt),
            statsAsOf: chatgpt.statsAsOf,
            statusNote: notes.isEmpty ? nil : notes.joined(separator: " · "),
            isStaleCache: chatgpt.isStaleCache || agy.isStaleCache
        )
    }

    public static func computeWeeklyBuckets(from dailyBuckets: [DailyBucket]) -> [WeeklyBucket] {
        var weeklyMap: [String: (agy: Int64, gpt: Int64)] = [:]
        for bucket in dailyBuckets where bucket.tokens > 0 {
            guard let weekStart = DateKeyHelper.weekStartDate(for: bucket.date) else { continue }
            var entry = weeklyMap[weekStart] ?? (0, 0)
            entry.agy = UsageMath.add(entry.agy, bucket.agyTokens)
            entry.gpt = UsageMath.add(entry.gpt, bucket.chatgptTokens)
            // Safety fallback for buckets with total tokens but unset split fields
            if bucket.agyTokens == 0 && bucket.chatgptTokens == 0 && bucket.tokens > 0 {
                entry.agy = UsageMath.add(entry.agy, bucket.tokens)
            }
            weeklyMap[weekStart] = entry
        }
        return weeklyMap
            .sorted { $0.key < $1.key }
            .map { startDate, pair in
                WeeklyBucket(
                    startDate: startDate,
                    tokens: UsageMath.add(pair.agy, pair.gpt),
                    agyTokens: pair.agy,
                    chatgptTokens: pair.gpt
                )
            }
    }

    public static func computeCumulativeBuckets(from dailyBuckets: [DailyBucket]) -> [DailyBucket] {
        var runningTotal: Int64 = 0
        var runningAgy: Int64 = 0
        var runningGPT: Int64 = 0
        return dailyBuckets
            .sorted { $0.date < $1.date }
            .map { bucket in
                runningTotal = UsageMath.add(runningTotal, bucket.tokens)
                runningAgy = UsageMath.add(runningAgy, bucket.agyTokens)
                runningGPT = UsageMath.add(runningGPT, bucket.chatgptTokens)
                return DailyBucket(
                    date: bucket.date,
                    tokens: runningTotal,
                    agyTokens: runningAgy,
                    chatgptTokens: runningGPT
                )
            }
    }

    public static func computeStreaks(
        activeDates: [String],
        referenceDate: Date = Date(),
        timeZone: TimeZone = .current
    ) -> (longest: Int, current: Int) {
        let dayNumbers = Set(activeDates.compactMap(DateKeyHelper.dayNumber(fromDateString:))).sorted()
        guard let lastActive = dayNumbers.last else {
            return (0, 0)
        }

        // Longest streak
        var longest = 1
        var run = 1
        for i in 1..<dayNumbers.count {
            if dayNumbers[i] == dayNumbers[i - 1] + 1 {
                run += 1
                if run > longest {
                    longest = run
                }
            } else {
                run = 1
            }
        }

        // Current streak (allow today or yesterday as the anchor so early-morning hours preserve the streak)
        let todayString = DateKeyHelper.dateString(from: referenceDate, timeZone: timeZone)
        guard let todayNumber = DateKeyHelper.dayNumber(fromDateString: todayString) else {
            return (longest, 0)
        }

        let current: Int
        if todayNumber - lastActive <= 1 {
            var streak = 1
            var idx = dayNumbers.count - 1
            while idx > 0 && dayNumbers[idx] == dayNumbers[idx - 1] + 1 {
                streak += 1
                idx -= 1
            }
            current = streak
        } else {
            current = 0
        }

        return (longest, current)
    }
}
