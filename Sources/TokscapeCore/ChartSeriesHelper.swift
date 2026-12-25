import Foundation

public struct NiceYAxisScale: Sendable, Equatable {
    public let maxValue: Double
    public let ticks: [Int64]

    public init(maxValue: Double, ticks: [Int64]) {
        self.maxValue = maxValue
        self.ticks = ticks
    }
}

public enum ChartSeriesHelper {
    /// Generates clean human-readable Y-axis ticks using [1, 2, 2.5, 5, 10] * 10^k steps (typically 3-5 intervals).
    public static func niceYAxis(maxValue rawMax: Int64, targetIntervals: Int = 4) -> NiceYAxisScale {
        guard rawMax > 0 else {
            return NiceYAxisScale(maxValue: 1.0, ticks: [0])
        }

        let target = Double(rawMax)
        let intervals = max(2, targetIntervals)
        let roughStep = target / Double(intervals)
        let exponent = floor(log10(roughStep))
        let magnitude = pow(10.0, exponent)
        let fraction = roughStep / magnitude

        let niceMultipliers: [Double] = [1.0, 2.0, 2.5, 5.0, 10.0]
        let niceFraction = niceMultipliers.first(where: { fraction <= $0 + 1e-9 }) ?? 10.0
        let stepDouble = niceFraction * magnitude
        let step = max(Int64(1), Int64(stepDouble.rounded()))

        var top = step
        while top < rawMax {
            if Int64.max - step < top {
                top = rawMax
                break
            }
            top += step
        }

        var ticks: [Int64] = []
        var value: Int64 = 0
        while value <= top {
            ticks.append(value)
            if Int64.max - step < value { break }
            value += step
        }
        if ticks.last != top {
            ticks.append(top)
        }

        return NiceYAxisScale(maxValue: Double(top), ticks: ticks)
    }

    /// Expands sparse cumulative daily buckets onto a continuous calendar grid so gaps appear as flat plateaus.
    /// Also clamps defensively to guarantee monotonic non-decreasing cumulative totals.
    public static func densifyCumulative(_ buckets: [DailyBucket]) -> [DailyBucket] {
        guard !buckets.isEmpty else { return [] }
        let sorted = buckets.sorted { $0.date < $1.date }

        guard sorted.count > 1,
              let firstDay = DateKeyHelper.dayNumber(fromDateString: sorted[0].date),
              let lastDay = DateKeyHelper.dayNumber(fromDateString: sorted[sorted.count - 1].date),
              lastDay >= firstDay,
              (lastDay - firstDay) <= 3_650
        else {
            return clampMonotonic(sorted)
        }

        var lookup: [Int64: DailyBucket] = [:]
        lookup.reserveCapacity(sorted.count)
        for bucket in sorted {
            if let day = DateKeyHelper.dayNumber(fromDateString: bucket.date) {
                lookup[day] = bucket
            }
        }

        var dense: [DailyBucket] = []
        dense.reserveCapacity(Int(lastDay - firstDay) + 1)

        var lastTotal: Int64 = 0
        var lastAgy: Int64 = 0
        var lastGPT: Int64 = 0

        for day in firstDay...lastDay {
            if let exact = lookup[day] {
                lastTotal = max(lastTotal, exact.tokens)
                lastAgy = max(lastAgy, exact.agyTokens)
                lastGPT = max(lastGPT, exact.chatgptTokens)
                dense.append(
                    DailyBucket(
                        date: exact.date,
                        tokens: lastTotal,
                        agyTokens: lastAgy,
                        chatgptTokens: lastGPT
                    )
                )
            } else {
                dense.append(
                    DailyBucket(
                        date: DateKeyHelper.dateString(fromDayNumber: day),
                        tokens: lastTotal,
                        agyTokens: lastAgy,
                        chatgptTokens: lastGPT
                    )
                )
            }
        }
        return dense
    }

    /// Linearly resamples a cumulative series onto a fixed-length normalized [0, 1] array.
    /// Linear interpolation preserves monotonicity and avoids cross-series vertex mismatches during animations.
    public static func sampleNormalized(_ dense: [DailyBucket], maxValue: Double, count: Int = 160) -> [Double] {
        guard count > 0 else { return [] }
        guard !dense.isEmpty, maxValue > 0 else {
            return Array(repeating: 0.0, count: count)
        }
        if dense.count == 1 || count == 1 {
            let v = min(1.0, max(0.0, Double(dense.last?.tokens ?? 0) / maxValue))
            return Array(repeating: v, count: count)
        }

        let lastIndex = Double(dense.count - 1)
        let denom = Double(count - 1)
        var result: [Double] = []
        result.reserveCapacity(count)

        var prev = 0.0
        for i in 0..<count {
            let pos = Double(i) / denom * lastIndex
            let lower = Int(floor(pos))
            let upper = min(dense.count - 1, lower + 1)
            let frac = pos - Double(lower)
            let y0 = Double(dense[lower].tokens)
            let y1 = Double(dense[upper].tokens)
            let interpolated = (y0 + (y1 - y0) * frac) / maxValue
            let clamped = min(1.0, max(prev, interpolated))
            result.append(clamped)
            prev = clamped
        }
        return result
    }

    private static func clampMonotonic(_ sorted: [DailyBucket]) -> [DailyBucket] {
        var lastTotal: Int64 = 0
        var lastAgy: Int64 = 0
        var lastGPT: Int64 = 0
        return sorted.map { bucket in
            lastTotal = max(lastTotal, bucket.tokens)
            lastAgy = max(lastAgy, bucket.agyTokens)
            lastGPT = max(lastGPT, bucket.chatgptTokens)
            return DailyBucket(
                date: bucket.date,
                tokens: lastTotal,
                agyTokens: lastAgy,
                chatgptTokens: lastGPT
            )
        }
    }
}
