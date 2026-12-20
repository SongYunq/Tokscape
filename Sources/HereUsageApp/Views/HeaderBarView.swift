import SwiftUI
import HereUsageCore

struct HeaderBarView: View {
    @Bindable var viewModel: UsageViewModel
    let palette: ThemePalette
    @Namespace private var headerGlassNS

    var body: some View {
        HStack(spacing: 16) {
            // Left: brand title & live sync subtitle
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("HereUsage")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)

                    if viewModel.currentSnapshot.isStaleCache {
                        Text("缓存")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.orange.opacity(0.14), in: .capsule)
                    }
                }

                Text(subtitleText)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            // Right: Liquid Glass segmented source switcher + refresh button
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    HStack(spacing: 2) {
                        ForEach(UsageSource.allCases) { source in
                            let isSelected = viewModel.selectedSource == source
                            Button {
                                viewModel.selectSource(source)
                            } label: {
                                Text(source.displayName)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .contentShape(.capsule)
                            }
                            .buttonStyle(.plain)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(palette.accent.opacity(0.16))
                                        .glassEffect(
                                            .regular.tint(palette.accent.opacity(0.18)).interactive(),
                                            in: .capsule
                                        )
                                        .glassEffectID("sourceActivePill", in: headerGlassNS)
                                        .glassEffectTransition(.matchedGeometry)
                                }
                            }
                        }
                    }
                    .padding(4)
                    .glassEffect(.regular, in: .capsule)
                    .glassEffectID("sourceGroup", in: headerGlassNS)

                    Button {
                        viewModel.manualRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .rotationEffect(.degrees(viewModel.isRefreshing ? 360 : 0))
                            .animation(
                                viewModel.isRefreshing
                                    ? .linear(duration: 0.9).repeatForever(autoreverses: false)
                                    : .easeOut(duration: 0.25),
                                value: viewModel.isRefreshing
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isRefreshing)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("refreshButton", in: headerGlassNS)
                    .help("刷新本地 Antigravity 与云端 ChatGPT 数据 (⌘R)")
                }
            }
        }
        .padding(.top, 10)
    }

    private var subtitleText: String {
        if viewModel.isRefreshing && !viewModel.hasLoadedOnce {
            return "正在同步 Antigravity 与 ChatGPT 用量..."
        }
        if viewModel.isRefreshing {
            return "正在增量刷新..."
        }
        if let note = viewModel.currentSnapshot.statusNote {
            return note
        }
        if let lastUpdated = viewModel.lastUpdated, lastUpdated != .distantPast {
            return "更新于 \(UsageFormatters.formatRelativeTime(lastUpdated))"
        }
        return "单窗口 · 零后台常驻"
    }
}
