import Foundation
import Testing
@testable import GoatMobileiOSCore

@Suite
@MainActor
struct UsageViewModelStateTests {
    private let now = Date(timeIntervalSince1970: 1_797_694_440)
    private var zone: TimeZone { TimeZone(secondsFromGMT: 0)! }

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
        #expect(UserDefaults.standard.object(forKey: "goat.usage.selection") == nil)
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

    @Test func tapTogglesADayAndDragDoesNotMoveIt() {
        let vm = model()
        vm.tapDay("2026-12-19")
        #expect(vm.selectedDayKey == "2026-12-19")
        vm.dragAcrossChart(to: "2026-12-18")
        vm.dragAcrossChart(to: "2026-12-17")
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
}
