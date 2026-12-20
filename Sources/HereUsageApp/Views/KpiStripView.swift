import SwiftUI
import HereUsageCore

struct KpiStripView: View {
    let snapshot: ProviderSnapshot
    let palette: ThemePalette

    var body: some View {
        HStack(spacing: 0) {
            KpiMetricCell(
                value: UsageFormatters.formatCompactTokens(snapshot.lifetimeTokens),
                label: "累计 Token 数",
                tooltip: "精确值：\(UsageFormatters.formatExactTokens(snapshot.lifetimeTokens)) tokens",
                accent: palette.accent
            )

            verticalDivider

            KpiMetricCell(
                value: UsageFormatters.formatCompactTokens(snapshot.peakDailyTokens),
                label: "Token 使用峰值",
                tooltip: "单日最高：\(UsageFormatters.formatExactTokens(snapshot.peakDailyTokens)) tokens",
                accent: nil
            )

            verticalDivider

            KpiMetricCell(
                value: UsageFormatters.formatDuration(seconds: snapshot.longestRunningTurnSec),
                label: "最长任务用时",
                tooltip: "总计 \(snapshot.longestRunningTurnSec) 秒（Antigravity 剔除 >10 分钟休眠间隔）",
                accent: nil
            )

            verticalDivider

            KpiMetricCell(
                value: UsageFormatters.formatStreak(snapshot.longestStreakDays),
                label: "最长连续天数",
                tooltip: "历史最长连续活跃 \(snapshot.longestStreakDays) 天",
                accent: nil
            )

            verticalDivider

            KpiMetricCell(
                value: UsageFormatters.formatStreak(snapshot.currentStreakDays),
                label: "当前连续天数",
                tooltip: "当前连续活跃 \(snapshot.currentStreakDays) 天",
                accent: nil
            )
        }
        .padding(.vertical, 20)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var verticalDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.09))
            .frame(width: 1, height: 34)
    }
}

private struct KpiMetricCell: View {
    let value: String
    let label: String
    let tooltip: String
    let accent: Color?

    var body: some View {
        VStack(spacing: 6) {
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(accent ?? .primary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(label)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
        .contentShape(.rect)
        .help(tooltip)
    }
}
