import Foundation
import Testing
@testable import GoatMobileiOSCore

@Suite
@MainActor
struct UsageViewModelStateTests {
    private let now = Date(timeIntervalSince1970: 1_797_694_440)
    private var zone: TimeZone { TimeZone(secondsFromGMT: 0)! }

    @Test func periodOnlyModelRequiresMatchingFilterAndNoDailyModelBuckets() {
        let identity = UsageModelIdentity(provider: .codex, model: "gpt")
        let modelRow = UsageModelRow(id: "codex:gpt", provider: .codex, model: "gpt", totalTokens: 12, costUsd: nil)
        var environment = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true,
            totals: UsageTotals(totalTokens: 12), models: [modelRow],
            modelChartData: .init(filter: [identity], buckets: [], periodModels: [identity]))
        #expect(model(snapshot: .init(environments: [environment])).periodOnlyModel == modelRow)
        environment.modelChartData?.buckets = [identity]
        #expect(model(snapshot: .init(environments: [environment])).periodOnlyModel == nil)
        environment.modelChartData?.buckets = []
        environment.modelChartData?.filter = nil
        #expect(model(snapshot: .init(environments: [environment])).periodOnlyModel == nil)
    }

    @Test func chatGPTUsageFollowsEnvironmentSelection() {
        let a = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true,
                                       chatGPTUsageAccounts: ["Codex on A"])
        let b = UsageEnvironmentRecord(id: "b", label: "B", enabled: true, connected: true,
                                       chatGPTUsageAccounts: ["Codex on B", "Codex on A"])
        let vm = model(snapshot: UsageSnapshot(environments: [a, b]))
        #expect(vm.chatGPTUsageAccounts == ["Codex on A", "Codex on B"])
        vm.toggleEnvironment("a")
        #expect(vm.chatGPTUsageAccounts == ["Codex on B", "Codex on A"])
        vm.toggleEnvironment("b")
        #expect(vm.chatGPTUsageAccounts.isEmpty)
    }

    private func model(snapshot: UsageSnapshot = .noEnvironments) -> UsageViewModel {
        UsageViewModel(service: nil, now: now, timeZone: zone, initialSnapshot: snapshot)
    }

    @Test func aNewScreenStartsAtSevenDaysAndBarAndDoesNotKeepThePreviousScreen() {
        let first = model()
        #expect(first.range == .sevenDays)
        #expect(first.chartKind == .bar)
        #expect(first.displayedChartKind == .bar)
        #expect(first.metric == .tokens)
        #expect(first.selectedDayKey == nil)
        first.selectRange(.all)
        first.selectChartKind(.line)
        first.selectMetric(.cost)
        first.tapDay("2026-12-01")
        let second = model()
        #expect(second.range == .sevenDays)
        #expect(second.chartKind == .bar)
        #expect(second.displayedChartKind == .bar)
        #expect(second.metric == .tokens)
        #expect(second.selectedDayKey == nil)
        #expect(second.tab == .limits)
    }

    @Test func longRangesOpenOnTheHeatmapUntilAChartKindIsChosen() {
        let vm = model()
        vm.selectRange(.thirtyDays)
        #expect(vm.displayedChartKind == .heatmap)
        #expect(vm.chartKindOptions == [.heatmap, .line, .bar])
        vm.selectRange(.sevenDays)
        #expect(vm.displayedChartKind == .bar)
        #expect(vm.chartKindOptions == [.line, .bar])

        vm.selectRange(.all)
        vm.selectChartKind(.line)
        #expect(vm.chartKind == .line)
        #expect(vm.displayedChartKind == .line)
        vm.selectChartKind(.heatmap)
        #expect(vm.displayedChartKind == .heatmap)
        #expect(vm.chartKind == .line)
        vm.selectRange(.oneDay)
        #expect(vm.displayedChartKind == .line)
    }

    @Test func tapTogglesADay() {
        let vm = model()
        vm.tapDay("2026-12-19")
        #expect(vm.selectedDayKey == "2026-12-19")
        vm.tapDay("2026-12-19")
        #expect(vm.selectedDayKey == nil)
        vm.tapDay("2026-12-18")
        vm.selectRange(.oneDay)
        #expect(vm.selectedDayKey == nil)
    }

    @Test func fleetTabIsFirstOnlyWhenTheSnapshotShowsIt() {
        let one = model(snapshot: .noEnvironments)
        #expect(one.fleetVisible == false)
        #expect(one.tabOptions.map(\.label) == ["Remaining", "Tokens & cost"])
        #expect(one.tab == .limits)

        let hub = UsageEnvironmentRecord(id: "hub", label: "Hub", enabled: true, connected: true, hubEnabled: true)
        let fleet = model(snapshot: UsageSnapshot(environments: [hub]))
        #expect(fleet.fleetVisible == true)
        #expect(fleet.tab == .fleet)
        #expect(fleet.tabOptions.map(\.value) == [.fleet, .limits, .usage])
        fleet.selectTab(.usage)
        #expect(fleet.tab == .usage)
    }

    @Test func nilServiceShowsTheEmptyEnvironmentCopyAndDoesNotInventNumbers() {
        let vm = model()
        #expect(vm.tokensPhase == .message("Connect an environment to see usage."))
        #expect(vm.limitsMessage == "Select an environment to see limits.")
        #expect(vm.mergedTokens == 0)
        #expect(vm.mergedCostUsd == 0)
        #expect(vm.isRefreshing == false)
    }

    @Test func choosingNoEnvironmentAsksTheReaderToSelectOne() {
        let record = UsageEnvironmentRecord(id: "a", label: "Studio", enabled: true, connected: true, hubEnabled: false)
        let vm = model(snapshot: UsageSnapshot(environments: [record]))
        vm.toggleEnvironment("a")
        #expect(vm.selectedEnvironmentIDs == Set())
        #expect(vm.tokensPhase == .message("Select an environment to see usage."))
        vm.selectAllEnvironments()
        #expect(vm.selectedEnvironmentIDs == nil)
    }

    @Test func newestReloadWinsWhenRequestsCompleteOutOfOrder() async {
        let service = DelayedUsageService()
        let vm = UsageViewModel(service: service)
        let first = Task { await vm.refresh() }
        while await service.count < 1 { await Task.yield() }
        let second = Task { await vm.refresh() }
        while await service.count < 2 { await Task.yield() }
        await service.complete(1, label: "new")
        await second.value
        await service.complete(0, label: "old")
        await first.value
        #expect(vm.snapshot.environments.first?.label == "new")
    }

    @Test func snapshotHostSuppressesChartOnlyInConnectedScope() {
        let environment = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true, isSnapshot: true)
        let vm = model(snapshot: UsageSnapshot(environments: [environment]))
        #expect(vm.showsLiveThreadSnapshots)
        vm.selectAllMachines()
        #expect(!vm.showsLiveThreadSnapshots)
    }

    @Test func unpricedShareIsWeightedByRecordCount() {
        let a = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true,
            totals: UsageTotals(unpricedShare: 0.5, records: 10))
        let b = UsageEnvironmentRecord(id: "b", label: "B", enabled: true, connected: true,
            totals: UsageTotals(unpricedShare: 0.1, records: 90))
        #expect(abs(mergeUsage([a, b]).totals.unpricedShare - 0.14) < 0.000001)
    }

    @Test func incompatibleContractTakesPrecedenceOverOtherStatus() {
        let older = UsageEnvironmentRecord(id: "a", label: "Studio", enabled: true, connected: false,
                                           error: "failed", contractMismatch: .serverBehind, hasSummary: true)
        #expect(usageEnvironmentSubtitle(older) == "Studio runs an older server version and is excluded from totals.")
        var newer = older
        newer.contractMismatch = .clientBehind
        #expect(usageEnvironmentSubtitle(newer) == "This client is older than the server on Studio; its usage is excluded from totals.")
    }

    @Test func missingCostBreakdownIsAttributedToOther() {
        let source = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true,
            totals: UsageTotals(costUsd: 5))
        let totals = mergeUsage([source]).totals
        #expect(totals.categoryCost?.unsplit == 5)
    }

    @Test func costBreakdownOnlyAppearsWithPositiveCostAndMergesSources() {
        let a = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true,
            totals: UsageTotals(costUsd: 2, categoryCost: .init(input: 1), speedCost: .init(fast: 2)))
        let b = UsageEnvironmentRecord(id: "b", label: "B", enabled: true, connected: true,
            totals: UsageTotals(costUsd: 3, categoryCost: .init(input: 2), speedCost: .init(fast: 3)))
        let vm = model(snapshot: UsageSnapshot(environments: [a, b]))
        #expect(vm.showsCostBreakdown)
        #expect(vm.merged.totals.categoryCost?.input == 3)
        #expect(vm.merged.totals.speedCost?.fast == 5)
        #expect(!model().showsCostBreakdown)
    }

    @Test func fleetScopeShowsMachineRowsAndReadFailures() {
        let environment = UsageEnvironmentRecord(id: "a", label: "Studio", enabled: true, connected: true)
        let snapshot = UsageSnapshot(environments: [environment], peers: [.init(id: "b", name: "Laptop", viaEnvironmentID: "a", online: false)],
            fleetLedgerStatus: .failed, fleetLedgerHost: "Studio",
            fleetLedgerMachines: [.init(id: "b", name: "Laptop", status: .offline)])
        let vm = model(snapshot: snapshot)
        vm.selectTab(.usage)
        #expect(vm.showsAllMachines)
        vm.selectAllMachines()
        #expect(vm.fleetLedgerNotice == "Couldn't read the other machines' usage. Try again.")
        #expect(vm.snapshot.fleetLedgerMachines.first?.status.notice(name: "Laptop") == "Laptop didn't answer. It may be offline or asleep.")
    }

    @Test func environmentSubtitleReportsRefreshProgress() {
        let empty = UsageEnvironmentRecord(id: "a", label: "A", enabled: true, connected: true)
        let saved = UsageEnvironmentRecord(id: "b", label: "B", enabled: true, connected: true,
                                           totals: UsageTotals(totalTokens: 1))
        #expect(usageEnvironmentSubtitle(empty, refreshing: true) == "Loading usage…")
        #expect(usageEnvironmentSubtitle(saved, refreshing: true) == "Updating usage…")
    }

    @Test func resetCreditShowsBusyUntilServiceFinishes() async {
        let service = DelayedCreditService()
        let vm = UsageViewModel(service: service)
        let task = Task { await vm.redeemResetCredit(accountID: "a") }
        while !(await service.started) { await Task.yield() }
        #expect(vm.resettingAccountID == "a")
        await service.finish()
        await task.value
        #expect(vm.resettingAccountID == nil)
    }
}

private actor DelayedCreditService: UsageServiceProtocol {
    private var request: CheckedContinuation<UsageResetCreditOutcome, any Error>?
    var started: Bool { request != nil }
    func loadUsage() async throws -> UsageSnapshot { .noEnvironments }
    func consumeResetCredit(accountID: String) async throws -> UsageResetCreditOutcome {
        try await withCheckedThrowingContinuation { request = $0 }
    }
    func finish() { request?.resume(returning: .reset); request = nil }
}

private actor DelayedUsageService: UsageServiceProtocol {
    private var requests: [CheckedContinuation<UsageSnapshot, any Error>] = []
    var count: Int { requests.count }

    func loadUsage() async throws -> UsageSnapshot {
        try await withCheckedThrowingContinuation { requests.append($0) }
    }

    func complete(_ index: Int, label: String) {
        requests[index].resume(returning: UsageSnapshot(environments: [
            UsageEnvironmentRecord(id: label, label: label, enabled: true, connected: true),
        ]))
    }

    func consumeResetCredit(accountID: String) async throws -> UsageResetCreditOutcome { .reset }
}

private final class UsageDefaultsNotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); defer { lock.unlock() }; value += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@Suite(.serialized)
@MainActor
struct UsageDefaultsTests {
    @Test func usageChoicesLeaveUserDefaultsUnchanged() async throws {
        let suiteName = "si.goat.usage-test.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let beforeSuite = suite.persistentDomain(forName: suiteName) as NSDictionary?
        let before = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        let counter = UsageDefaultsNotificationCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { _ in counter.increment() }
        defer { NotificationCenter.default.removeObserver(observer) }
        let service = PreviewUsageService()
        let model = UsageViewModel(service: service)
        await model.loadIfNeeded()
        model.selectTab(.fleet)
        model.selectTab(.limits)
        model.selectRange(.all)
        model.selectMetric(.cost)
        model.selectChartKind(.line)
        model.tapDay("2026-12-19")
        model.selectAllMachines()
        model.selectTab(.usage)
        model.toggleEnvironment("studio")
        model.selectAllEnvironments()
        await model.refresh()
        await model.redeemResetCredit(accountID: "codex-1")
        let afterSuite = suite.persistentDomain(forName: suiteName) as NSDictionary?
        let after = UserDefaults.standard.dictionaryRepresentation() as NSDictionary
        #expect(beforeSuite == afterSuite)
        #expect(before == after)
        #expect(counter.count == 0)
    }
}
