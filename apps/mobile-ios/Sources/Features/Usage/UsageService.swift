import Foundation

/// The usage screen's data seam. The packaged app boots `UnconfiguredGoatCoreClient` and passes nil.
public protocol UsageServiceProtocol: Sendable {
    /// Usage for the selected range window (RN useUsage(window), UsageRouteScreen.tsx:133-136).
    func loadUsage(window: UsageWindow) async throws -> UsageSnapshot
    func consumeResetCredit(accountID: String) async throws -> UsageResetCreditOutcome
}

#if DEBUG
/// Sample rows for SwiftUI previews and headless evidence only. Production never constructs this.
public struct PreviewUsageService: UsageServiceProtocol {
    public init() {}

    public func consumeResetCredit(accountID: String) async throws -> UsageResetCreditOutcome {
        _ = accountID
        return .reset
    }

    public func loadUsage(window: UsageWindow) async throws -> UsageSnapshot {
        _ = window
        let codex = UsageProviderAmount(provider: .codex, totalTokens: 1_200_000, costUsd: 6.4)
        let claude = UsageProviderAmount(provider: .claude, totalTokens: 800_000, costUsd: 4.1)
        let days = ["2026-12-13", "2026-12-14", "2026-12-15", "2026-12-16", "2026-12-17", "2026-12-18", "2026-12-19"]
        let daily = days.enumerated().map { index, day in
            UsageBucket(
                key: day,
                totalTokens: 200_000 + index * 40_000,
                costUsd: 1.1 + Double(index) * 0.2,
                sessions: 2 + index,
                byProvider: [codex, claude]
            )
        }
        let environment = UsageEnvironmentRecord(
            id: "studio",
            label: "Mac Studio",
            enabled: true,
            connected: true,
            hubEnabled: true,
            daily: daily,
            hourly: [UsageBucket(key: "2026-12-19T09:00:00.000Z", totalTokens: 3_000_000, costUsd: 20,
                                 sessions: 4, byProvider: [codex, claude])],
            totals: UsageTotals(
                totalTokens: 2_000_000,
                costUsd: 10.5,
                sessions: 12,
                cachedInputTokens: 900_000,
                uncachedInputTokens: 400_000,
                cacheCreationTokens: 20_000,
                outputTokens: 300_000,
                reasoningTokens: 40_000,
                cacheSavingsUsd: 3.2,
                unpricedShare: 0.04,
                categoryCost: UsageCategoryCost(input: 3, cacheRead: 1, cacheWrite: 0.5, output: 6),
                speedCost: UsageSpeedCost(standard: 8, fast: 2.5, premium: 0.5)
            ),
            providers: [codex, claude],
            models: [
                UsageModelRow(id: "codex:gpt", provider: .codex, model: "gpt-6.1", totalTokens: 1_200_000, costUsd: 6.4),
            ],
            limits: [
                UsageLimitAccount(
                    id: "codex-1",
                    provider: .codex,
                    name: "Codex",
                    plan: "Pro",
                    status: .ready,
                    windows: [UsageLimitWindow(id: "week", label: "Weekly", usedPercent: 37)],
                    resetCredits: UsageResetCredits(availableCount: 2, expiresIn: "3d 0h", canManage: true),
                    signedInLabels: ["Mac Studio"]
                ),
            ]
        )
        return UsageSnapshot(
            environments: [environment, UsageEnvironmentRecord(
                id: "laptop", label: "Laptop", enabled: true, connected: true,
                totals: UsageTotals(categoryCost: .init(), speedCost: .init())
            )],
            fleetMachines: [
                UsageFleetMachine(id: "studio", name: "Mac Studio", online: true, runningCount: 1, statusLabel: "Connected"),
                UsageFleetMachine(id: "laptop", name: "Laptop", online: true, statusLabel: "Connected"),
            ]
        )
    }
}
#endif
