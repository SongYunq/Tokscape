import SwiftUI
import TokscapeCore

struct ThemePalette {
    let accent: Color
    let emptyCell: Color
    let levelColors: [Color]
    let chartTop: Color
    let chartBottom: Color

    static func forSource(_ source: UsageSource, colorScheme: ColorScheme) -> ThemePalette {
        let isDark = colorScheme == .dark
        switch source {
        case .agy:
            if isDark {
                return ThemePalette(
                    accent: Color(red: 0.25, green: 0.72, blue: 0.98),
                    emptyCell: Color.white.opacity(0.08),
                    levelColors: [
                        Color(red: 0.14, green: 0.33, blue: 0.48),
                        Color(red: 0.16, green: 0.47, blue: 0.68),
                        Color(red: 0.20, green: 0.62, blue: 0.88),
                        Color(red: 0.32, green: 0.77, blue: 0.99),
                        Color(red: 0.60, green: 0.89, blue: 1.00)
                    ],
                    chartTop: Color(red: 0.25, green: 0.72, blue: 0.98).opacity(0.42),
                    chartBottom: Color(red: 0.25, green: 0.72, blue: 0.98).opacity(0.02)
                )
            }
            return ThemePalette(
                accent: Color(red: 0.08, green: 0.50, blue: 0.85),
                emptyCell: Color.black.opacity(0.055),
                levelColors: [
                    Color(red: 0.84, green: 0.93, blue: 0.99),
                    Color(red: 0.61, green: 0.83, blue: 0.96),
                    Color(red: 0.29, green: 0.67, blue: 0.91),
                    Color(red: 0.09, green: 0.49, blue: 0.80),
                    Color(red: 0.05, green: 0.31, blue: 0.56)
                ],
                chartTop: Color(red: 0.09, green: 0.49, blue: 0.80).opacity(0.30),
                chartBottom: Color(red: 0.09, green: 0.49, blue: 0.80).opacity(0.02)
            )
        case .all:
            if isDark {
                return ThemePalette(
                    accent: Color(red: 0.655, green: 0.545, blue: 0.980),
                    emptyCell: Color.white.opacity(0.08),
                    levelColors: [
                        Color(red: 0.24, green: 0.18, blue: 0.39),
                        Color(red: 0.36, green: 0.25, blue: 0.62),
                        Color(red: 0.52, green: 0.36, blue: 0.86),
                        Color(red: 0.68, green: 0.55, blue: 0.98),
                        Color(red: 0.84, green: 0.77, blue: 1.00)
                    ],
                    chartTop: Color(red: 0.655, green: 0.545, blue: 0.980).opacity(0.42),
                    chartBottom: Color(red: 0.655, green: 0.545, blue: 0.980).opacity(0.02)
                )
            }
            return ThemePalette(
                accent: Color(red: 0.486, green: 0.227, blue: 0.929),
                emptyCell: Color.black.opacity(0.055),
                levelColors: [
                    Color(red: 0.93, green: 0.90, blue: 0.99),
                    Color(red: 0.80, green: 0.72, blue: 0.98),
                    Color(red: 0.64, green: 0.46, blue: 0.96),
                    Color(red: 0.49, green: 0.23, blue: 0.93),
                    Color(red: 0.32, green: 0.12, blue: 0.64)
                ],
                chartTop: Color(red: 0.486, green: 0.227, blue: 0.929).opacity(0.30),
                chartBottom: Color(red: 0.486, green: 0.227, blue: 0.929).opacity(0.02)
            )
        case .chatgpt:
            if isDark {
                return ThemePalette(
                    accent: Color(red: 0.98, green: 0.52, blue: 0.25),
                    emptyCell: Color.white.opacity(0.08),
                    levelColors: [
                        Color(red: 0.40, green: 0.23, blue: 0.14),
                        Color(red: 0.61, green: 0.32, blue: 0.15),
                        Color(red: 0.82, green: 0.42, blue: 0.17),
                        Color(red: 0.96, green: 0.56, blue: 0.25),
                        Color(red: 1.00, green: 0.74, blue: 0.44)
                    ],
                    chartTop: Color(red: 0.98, green: 0.52, blue: 0.25).opacity(0.42),
                    chartBottom: Color(red: 0.98, green: 0.52, blue: 0.25).opacity(0.02)
                )
            }
            return ThemePalette(
                accent: Color(red: 0.90, green: 0.39, blue: 0.12),
                emptyCell: Color.black.opacity(0.055),
                levelColors: [
                    Color(red: 0.99, green: 0.89, blue: 0.82),
                    Color(red: 0.97, green: 0.76, blue: 0.60),
                    Color(red: 0.95, green: 0.56, blue: 0.30),
                    Color(red: 0.85, green: 0.34, blue: 0.09),
                    Color(red: 0.58, green: 0.18, blue: 0.04)
                ],
                chartTop: Color(red: 0.92, green: 0.42, blue: 0.14).opacity(0.30),
                chartBottom: Color(red: 0.92, green: 0.42, blue: 0.14).opacity(0.02)
            )
        }
    }
}

struct ContentView: View {
    @Bindable var viewModel: UsageViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = ThemePalette.forSource(viewModel.selectedSource, colorScheme: colorScheme)
        let snapshot = viewModel.currentSnapshot

        ZStack {
            AmbientBackdrop(source: viewModel.selectedSource, colorScheme: colorScheme)

            VStack(spacing: 20) {
                HeaderBarView(viewModel: viewModel, palette: palette)

                KpiStripView(snapshot: snapshot, palette: palette)

                BreakdownBarView(
                    source: viewModel.selectedSource,
                    dashboard: viewModel.dashboard,
                    palette: palette
                )

                ActivityPanelView(
                    viewModel: viewModel,
                    snapshot: snapshot,
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 24)
        }
        .onAppear {
            viewModel.onAppear()
        }
    }
}

private struct AmbientBackdrop: View {
    let source: UsageSource
    let colorScheme: ColorScheme

    var body: some View {
        ZStack {
            if colorScheme == .dark {
                LinearGradient(
                    colors: [
                        Color(red: 0.09, green: 0.10, blue: 0.12),
                        Color(red: 0.11, green: 0.11, blue: 0.14),
                        Color(red: 0.08, green: 0.09, blue: 0.11)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color(red: 0.975, green: 0.975, blue: 0.985),
                        Color(red: 0.965, green: 0.962, blue: 0.958),
                        Color(red: 0.948, green: 0.955, blue: 0.970)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            // Soft radial gradients replicate luminous halos behind Liquid Glass without expensive offscreen blur passes.
            RadialGradient(
                colors: [primaryHaloColor, primaryHaloColor.opacity(0)],
                center: UnitPoint(x: 0.22, y: 0.16),
                startRadius: 20,
                endRadius: 340
            )
            .allowsHitTesting(false)

            RadialGradient(
                colors: [secondaryHaloColor, secondaryHaloColor.opacity(0)],
                center: UnitPoint(x: 0.80, y: 0.82),
                startRadius: 20,
                endRadius: 360
            )
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: source)
    }

    private var primaryHaloColor: Color {
        let opacity = colorScheme == .dark ? 0.22 : 0.24
        switch source {
        case .agy:
            return Color(red: 0.20, green: 0.65, blue: 0.98).opacity(opacity)
        case .chatgpt:
            return Color(red: 0.98, green: 0.56, blue: 0.28).opacity(opacity)
        case .all:
            return Color(red: 0.55, green: 0.32, blue: 0.96).opacity(opacity)
        }
    }

    private var secondaryHaloColor: Color {
        let opacity = colorScheme == .dark ? 0.16 : 0.18
        switch source {
        case .agy:
            return Color(red: 0.35, green: 0.85, blue: 0.80).opacity(opacity)
        case .chatgpt:
            return Color(red: 0.95, green: 0.72, blue: 0.38).opacity(opacity)
        case .all:
            return Color(red: 0.40, green: 0.52, blue: 0.98).opacity(opacity)
        }
    }
}
