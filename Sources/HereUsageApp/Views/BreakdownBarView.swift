import SwiftUI
import HereUsageCore

struct BreakdownBarView: View {
    let source: UsageSource
    let dashboard: UsageDashboardState
    let palette: ThemePalette

    var body: some View {
        Group {
            switch source {
            case .all:
                combinedContent
            case .agy:
                agyContent
            case .chatgpt:
                chatgptContent
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var combinedContent: some View {
        let total = max(1, dashboard.combined.lifetimeTokens)
        let hasData = dashboard.combined.lifetimeTokens > 0
        let agyRatio = hasData ? Double(dashboard.agy.lifetimeTokens) / Double(total) : 0.0
        let gptRatio = hasData ? Double(dashboard.chatgpt.lifetimeTokens) / Double(total) : 0.0

        return HStack(spacing: 20) {
            // Dual-source share bar
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 12) {
                    legendDot(
                        color: Color(red: 0.90, green: 0.39, blue: 0.12),
                        title: "ChatGPT",
                        value: "\(UsageFormatters.formatCompactTokens(dashboard.chatgpt.lifetimeTokens)) · \(UsageFormatters.formatPercentage(gptRatio))"
                    )
                    legendDot(
                        color: Color(red: 0.09, green: 0.52, blue: 0.86),
                        title: "Antigravity",
                        value: "\(UsageFormatters.formatCompactTokens(dashboard.agy.lifetimeTokens)) · \(UsageFormatters.formatPercentage(agyRatio))"
                    )
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.07))
                        HStack(spacing: 2) {
                            if gptRatio > 0 {
                                Capsule()
                                    .fill(Color(red: 0.90, green: 0.39, blue: 0.12))
                                    .frame(width: max(6, geo.size.width * gptRatio))
                            }
                            if agyRatio > 0 {
                                Capsule()
                                    .fill(Color(red: 0.09, green: 0.52, blue: 0.86))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .frame(height: 6)
            }
            .frame(maxWidth: .infinity)

            miniDivider

            miniStat(title: "今日总计", value: UsageFormatters.formatCompactTokens(dashboard.combined.todayTokens))
            miniStat(title: "总会话数", value: "\(dashboard.combined.totalThreads)")
        }
    }

    private var agyContent: some View {
        let agy = dashboard.agy
        let input = agy.inputTokens ?? 0
        let cache = agy.cacheReadTokens ?? 0
        let output = agy.outputTokens ?? 0
        let sum = max(1, input + cache + output)
        let cacheHitRate = (input + cache) > 0 ? Double(cache) / Double(input + cache) : 0
        let topThree = Array(agy.topModels.prefix(3))

        return HStack(spacing: 16) {
            HStack(spacing: 14) {
                miniStat(title: "Input", value: UsageFormatters.formatCompactTokens(input))
                miniStat(title: "Cache Read", value: UsageFormatters.formatCompactTokens(cache))
                miniStat(title: "Output", value: UsageFormatters.formatCompactTokens(output))
                miniStat(title: "缓存命中率", value: UsageFormatters.formatPercentage(cacheHitRate))
                miniStat(title: "会话数", value: "\(agy.totalThreads)")
            }

            if !topThree.isEmpty {
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    ForEach(topThree) { item in
                        HStack(spacing: 4) {
                            Text(UsageFormatters.friendlyModelName(item.model))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                            Text(UsageFormatters.formatPercentage(Double(item.tokens) / Double(sum)))
                                .font(.system(size: 10.5, weight: .regular))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(palette.accent.opacity(0.11), in: .capsule)
                        .help("\(item.model)：\(UsageFormatters.formatExactTokens(item.tokens)) tokens（\(item.steps) 步）")
                    }
                }
            }
        }
    }

    private var chatgptContent: some View {
        let gpt = dashboard.chatgpt
        return HStack(spacing: 20) {
            miniStat(title: "今日用量", value: UsageFormatters.formatCompactTokens(gpt.todayTokens))
            miniStat(title: "总会话数", value: "\(gpt.totalThreads)")

            if let asOf = gpt.statsAsOf {
                miniStat(title: "统计截止", value: formatISOShort(asOf))
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                Circle()
                    .fill(gpt.isStaleCache ? Color.orange : (gpt.lifetimeTokens > 0 ? Color.green : Color.secondary))
                    .frame(width: 7, height: 7)
                Text(gpt.statusNote ?? "已通过 Codex 登录态同步全账号汇总")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func legendDot(color: Color, title: String, value: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            Text(value)
                .font(.system(size: 11.5, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
    }

    private func miniStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private var miniDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.09))
            .frame(width: 1, height: 28)
    }

    private func formatISOShort(_ raw: String) -> String {
        if raw.count >= 10 {
            let prefix = String(raw.prefix(10))
            return DateKeyHelper.formatShortDate(prefix)
        }
        return raw
    }
}
