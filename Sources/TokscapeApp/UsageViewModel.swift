import Foundation
import Observation
import SwiftUI
import TokscapeCore

struct PreparedSourceVisuals: Equatable {
    static let curveSampleCount = 160

    let heatmapGrid: HeatmapGridModel
    let weeklyYScale: NiceYAxisScale
    let cumulativeDenseDays: [DailyBucket]
    let cumulativeYScale: NiceYAxisScale
    let cumulativeNormalizedSamples: [Double]

    static let empty = PreparedSourceVisuals(
        heatmapGrid: .empty,
        weeklyYScale: ChartSeriesHelper.niceYAxis(maxValue: 0),
        cumulativeDenseDays: [],
        cumulativeYScale: ChartSeriesHelper.niceYAxis(maxValue: 0),
        cumulativeNormalizedSamples: Array(repeating: 0.0, count: curveSampleCount)
    )

    static func build(from snapshot: ProviderSnapshot, referenceDate: Date = Date()) -> PreparedSourceVisuals {
        let grid = HeatmapGridModel.build(from: snapshot.dailyBuckets, referenceDate: referenceDate)

        let weeklyMax = snapshot.weeklyBuckets.map(\.tokens).max() ?? 0
        let weeklyScale = ChartSeriesHelper.niceYAxis(maxValue: weeklyMax)

        let dense = ChartSeriesHelper.densifyCumulative(snapshot.cumulativeBuckets)
        let cumulativeMax = dense.last?.tokens ?? 0
        let cumulativeScale = ChartSeriesHelper.niceYAxis(maxValue: cumulativeMax)
        let samples = ChartSeriesHelper.sampleNormalized(
            dense,
            maxValue: cumulativeScale.maxValue,
            count: curveSampleCount
        )

        return PreparedSourceVisuals(
            heatmapGrid: grid,
            weeklyYScale: weeklyScale,
            cumulativeDenseDays: dense,
            cumulativeYScale: cumulativeScale,
            cumulativeNormalizedSamples: samples
        )
    }
}

@MainActor
@Observable
final class UsageViewModel {
    private let service: UsageService
    private var hasBootstrapped = false
    private var lastManualRefreshAt: Date = .distantPast
    private let manualDebounceSeconds: TimeInterval = 3.0
    private var visualsBySource: [UsageSource: PreparedSourceVisuals] = [:]

    var dashboard: UsageDashboardState = .empty
    var selectedSource: UsageSource = .all
    var selectedMode: ActivityMode = .daily
    var isRefreshing: Bool = false
    var hasLoadedOnce: Bool = false
    var lastUpdated: Date?

    var currentSnapshot: ProviderSnapshot {
        dashboard.snapshot(for: selectedSource)
    }

    var currentVisuals: PreparedSourceVisuals {
        visualsBySource[selectedSource] ?? .empty
    }

    init(service: UsageService = UsageService()) {
        self.service = service
    }

    func onAppear() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        isRefreshing = true

        Task {
            if let cached = await service.loadCachedDashboard() {
                let prepared = Self.precomputeAllVisuals(for: cached)
                withAnimation(.easeOut(duration: 0.22)) {
                    self.dashboard = cached
                    self.visualsBySource = prepared
                    self.lastUpdated = cached.updatedAt
                    self.hasLoadedOnce = true
                }
            }
            await performRefresh(forceRemote: false)
        }
    }

    func manualRefresh() {
        let now = Date()
        guard !isRefreshing else { return }
        guard now.timeIntervalSince(lastManualRefreshAt) >= manualDebounceSeconds else { return }
        lastManualRefreshAt = now
        isRefreshing = true

        Task {
            await performRefresh(forceRemote: true)
        }
    }

    func selectSource(_ source: UsageSource) {
        guard source != selectedSource else { return }
        withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
            selectedSource = source
        }
    }

    func selectMode(_ mode: ActivityMode) {
        guard mode != selectedMode else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            selectedMode = mode
        }
    }

    private func performRefresh(forceRemote: Bool) async {
        defer { isRefreshing = false }

        let next = await service.refresh(forceRemote: forceRemote)
        let prepared = Self.precomputeAllVisuals(for: next)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            self.dashboard = next
            self.visualsBySource = prepared
            self.lastUpdated = next.updatedAt
            self.hasLoadedOnce = true
        }
    }

    private static func precomputeAllVisuals(
        for dashboard: UsageDashboardState,
        referenceDate: Date = Date()
    ) -> [UsageSource: PreparedSourceVisuals] {
        [
            .all: PreparedSourceVisuals.build(from: dashboard.combined, referenceDate: referenceDate),
            .agy: PreparedSourceVisuals.build(from: dashboard.agy, referenceDate: referenceDate),
            .chatgpt: PreparedSourceVisuals.build(from: dashboard.chatgpt, referenceDate: referenceDate)
        ]
    }
}
