import Charts
import SwiftUI
import HereUsageCore

struct WeeklyBarChartView: View {
    let weeklyBuckets: [WeeklyBucket]
    let source: UsageSource
    let palette: ThemePalette

    @State private var selectedWeekStart: String?

    private var activeBucket: WeeklyBucket? {
        if let selectedWeekStart {
            return weeklyBuckets.first(where: { $0.startDate == selectedWeekStart })
        }
        return weeklyBuckets.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let bucket = activeBucket {
                HStack(spacing: 12) {
                    Text(DateKeyHelper.formatWeekRange(startDate: bucket.startDate))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text(UsageFormatters.formatCompactTokens(bucket.tokens))
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(palette.accent)
                        .contentTransition(.numericText())

                    if source == .all {
                        Text("ChatGPT \(UsageFormatters.formatCompactTokens(bucket.chatgptTokens))  ·  Antigravity \(UsageFormatters.formatCompactTokens(bucket.agyTokens))")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)
            }

            if weeklyBuckets.isEmpty {
                emptyChartPlaceholder
            } else {
                Chart(weeklyBuckets) { bucket in
                    let isHighlighted = selectedWeekStart == nil || selectedWeekStart == bucket.startDate
                    BarMark(
                        x: .value("周", bucket.startDate),
                        y: .value("Tokens", bucket.tokens)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [palette.accent, palette.accent.opacity(0.62)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .opacity(isHighlighted ? 1.0 : 0.35)
                    .cornerRadius(5)
                }
                .chartXSelection(value: $selectedWeekStart)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                            .foregroundStyle(Color.primary.opacity(0.08))
                        AxisValueLabel {
                            if let num = value.as(Int64.self) {
                                Text(UsageFormatters.formatCompactTokens(num))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: xAxisTickValues) { value in
                        AxisValueLabel {
                            if let dateStr = value.as(String.self) {
                                Text(DateKeyHelper.formatShortDate(dateStr))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var xAxisTickValues: [String] {
        guard weeklyBuckets.count > 6 else { return weeklyBuckets.map(\.startDate) }
        let step = max(1, weeklyBuckets.count / 6)
        var ticks: [String] = []
        for idx in stride(from: 0, to: weeklyBuckets.count, by: step) {
            ticks.append(weeklyBuckets[idx].startDate)
        }
        return ticks
    }

    private var emptyChartPlaceholder: some View {
        Text("暂无每周活动数据")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct CumulativeAreaChartView: View {
    let cumulativeBuckets: [DailyBucket]
    let source: UsageSource
    let palette: ThemePalette

    @State private var selectedDate: String?

    private var activeBucket: DailyBucket? {
        if let selectedDate {
            return cumulativeBuckets.first(where: { $0.date == selectedDate })
        }
        return cumulativeBuckets.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let bucket = activeBucket {
                HStack(spacing: 12) {
                    Text(DateKeyHelper.formatDisplayDate(bucket.date))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)

                    Text("累计 \(UsageFormatters.formatCompactTokens(bucket.tokens))")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(palette.accent)
                        .contentTransition(.numericText())

                    if source == .all {
                        Text("ChatGPT \(UsageFormatters.formatCompactTokens(bucket.chatgptTokens))  ·  Antigravity \(UsageFormatters.formatCompactTokens(bucket.agyTokens))")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular, in: .capsule)
            }

            if cumulativeBuckets.isEmpty {
                Text("暂无累计数据")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart(cumulativeBuckets) { bucket in
                    AreaMark(
                        x: .value("日期", bucket.date),
                        y: .value("累计 Tokens", bucket.tokens)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [palette.chartTop, palette.chartBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .interpolationMethod(.catmullRom)

                    LineMark(
                        x: .value("日期", bucket.date),
                        y: .value("累计 Tokens", bucket.tokens)
                    )
                    .foregroundStyle(palette.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.catmullRom)

                    if let selectedDate, selectedDate == bucket.date {
                        RuleMark(x: .value("选中", selectedDate))
                            .foregroundStyle(palette.accent.opacity(0.45))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                        PointMark(
                            x: .value("日期", bucket.date),
                            y: .value("累计 Tokens", bucket.tokens)
                        )
                        .foregroundStyle(palette.accent)
                        .symbolSize(58)
                    }
                }
                .chartXSelection(value: $selectedDate)
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                            .foregroundStyle(Color.primary.opacity(0.08))
                        AxisValueLabel {
                            if let num = value.as(Int64.self) {
                                Text(UsageFormatters.formatCompactTokens(num))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: xAxisTickValues) { value in
                        AxisValueLabel {
                            if let dateStr = value.as(String.self) {
                                Text(DateKeyHelper.formatShortDate(dateStr))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var xAxisTickValues: [String] {
        guard cumulativeBuckets.count > 6 else { return cumulativeBuckets.map(\.date) }
        let step = max(1, cumulativeBuckets.count / 6)
        var ticks: [String] = []
        for idx in stride(from: 0, to: cumulativeBuckets.count, by: step) {
            ticks.append(cumulativeBuckets[idx].date)
        }
        return ticks
    }
}
