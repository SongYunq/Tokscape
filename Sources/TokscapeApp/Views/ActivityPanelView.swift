import SwiftUI
import TokscapeCore

struct ActivityPanelView: View {
    @Bindable var viewModel: UsageViewModel
    let snapshot: ProviderSnapshot
    let palette: ThemePalette
    @Namespace private var modeGlassNS

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Section header + Liquid Glass mode tabs (每天 / 每周 / 累计总量)
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Token 活动")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)

                    Text(activitySubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                GlassEffectContainer(spacing: 4) {
                    HStack(spacing: 2) {
                        ForEach(ActivityMode.allCases) { mode in
                            let isSelected = viewModel.selectedMode == mode
                            Button {
                                viewModel.selectMode(mode)
                            } label: {
                                Text(mode.displayName)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .contentShape(.capsule)
                            }
                            .buttonStyle(.plain)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(palette.accent.opacity(0.14))
                                        .glassEffect(
                                            .regular.tint(palette.accent.opacity(0.14)).interactive(),
                                            in: .capsule
                                        )
                                        .glassEffectID("activityModePill", in: modeGlassNS)
                                        .glassEffectTransition(.matchedGeometry)
                                }
                            }
                        }
                    }
                    .padding(3)
                    .glassEffect(.regular, in: .capsule)
                }
            }

            // Main visualization area
            let visuals = viewModel.currentVisuals
            ZStack {
                switch viewModel.selectedMode {
                case .daily:
                    HeatmapCanvasView(
                        gridModel: visuals.heatmapGrid,
                        source: viewModel.selectedSource,
                        palette: palette
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))

                case .weekly:
                    WeeklyBarChartView(
                        weeklyBuckets: snapshot.weeklyBuckets,
                        yScale: visuals.weeklyYScale,
                        source: viewModel.selectedSource,
                        palette: palette
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))

                case .cumulative:
                    CumulativeAreaChartView(
                        denseDays: visuals.cumulativeDenseDays,
                        yScale: visuals.cumulativeYScale,
                        normalizedSamples: visuals.cumulativeNormalizedSamples,
                        source: viewModel.selectedSource,
                        palette: palette
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.99)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var activitySubtitle: String {
        switch viewModel.selectedMode {
        case .daily:
            let activeDays = snapshot.dailyBuckets.filter { $0.tokens > 0 }.count
            return "最近一年 · 活跃 \(activeDays) 天"
        case .weekly:
            return "按周汇总（每周一为起始日）· 共 \(snapshot.weeklyBuckets.count) 周"
        case .cumulative:
            return "历史累计消耗增长曲线"
        }
    }
}
