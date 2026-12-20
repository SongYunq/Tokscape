import Foundation
import Observation
import SwiftUI
import HereUsageCore

@MainActor
@Observable
final class UsageViewModel {
    private let service: UsageService
    private var hasBootstrapped = false
    private var lastManualRefreshAt: Date = .distantPast
    private let manualDebounceSeconds: TimeInterval = 3.0

    var dashboard: UsageDashboardState = .empty
    var selectedSource: UsageSource = .all
    var selectedMode: ActivityMode = .daily
    var isRefreshing: Bool = false
    var hasLoadedOnce: Bool = false
    var lastUpdated: Date?

    var currentSnapshot: ProviderSnapshot {
        dashboard.snapshot(for: selectedSource)
    }

    init(service: UsageService = UsageService()) {
        self.service = service
    }

    func onAppear() {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        Task {
            if let cached = await service.loadCachedDashboard() {
                withAnimation(.easeOut(duration: 0.22)) {
                    self.dashboard = cached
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
        isRefreshing = true
        defer { isRefreshing = false }

        let next = await service.refresh(forceRemote: forceRemote)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            self.dashboard = next
            self.lastUpdated = next.updatedAt
            self.hasLoadedOnce = true
        }
    }
}
