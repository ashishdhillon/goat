import Foundation
import XCTest
@testable import GoatMobileiOSCore

final class BotsAndThreadsTests: XCTestCase {
    @MainActor
    func testBotsRosterUsesRNSectionsAndStatusInsteadOfSearchOrQuickPrompt() {
        let suite = "bots.and.threads." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let bots = PreviewGoatCoreFixtures.sampleBots
        let botsVM = BotsViewModel(
            pinStore: UserDefaultsBotPinStore(defaults: defaults),
            computerID: "mac-studio"
        )
        XCTAssertEqual(
            botsVM.sections(for: bots).pinned.map(\.id),
            ["bot-main", "bot-review", "bot-ci-shared"]
        )
        XCTAssertTrue(botsVM.sections(for: bots).unpinned.isEmpty)
        XCTAssertEqual(BotStatusLine.resolve(bots[0], isMain: true).subtitle, "Needs you · \(bots[0].machineName)")
        XCTAssertEqual(BotStatusLine.resolve(bots[2], isMain: false).subtitle, "Needs you · cc-linux-01")
        botsVM.unpin(botID: "bot-review", in: bots)
        XCTAssertEqual(botsVM.sections(for: bots).pinned.map(\.id), ["bot-main", "bot-ci-shared"])
        XCTAssertEqual(botsVM.sections(for: bots).unpinned.map(\.id), ["bot-review"])
    }

    @MainActor
    func testThreadsSearchGroupingFiltersPinArchiveReverseStatesAndKeysetPagination() async {
        let client = PreviewGoatCoreClient()
        let threadsVM = ThreadsViewModel()

        // Initial FTS-ready search returns page 1 with cursor-page-2
        await threadsVM.executeSearch(using: client)
        XCTAssertTrue(threadsVM.hasMore)
        XCTAssertEqual(threadsVM.nextCursor, "cursor-page-2")
        let initialCount = threadsVM.pagedItems.count
        XCTAssertEqual(initialCount, 4) // 5 total sample threads, 1 is archived and excluded by default

        // Keyset pagination loads page 2 without duplicates and clears cursor
        await threadsVM.loadMore(using: client)
        XCTAssertFalse(threadsVM.hasMore)
        XCTAssertNil(threadsVM.nextCursor)
        XCTAssertEqual(threadsVM.pagedItems.count, 6)

        // Project grouping vs flat mode
        let groups = threadsVM.groupedByProject(from: threadsVM.pagedItems)
        XCTAssertEqual(groups.map(\.project), ["goat", "pen-node"])

        // OwnedAgentsOnly filter excludes shared nightly CI thread
        threadsVM.ownedAgentsOnly = true
        let ownedThreads = threadsVM.filteredThreads(from: threadsVM.pagedItems)
        XCTAssertFalse(ownedThreads.contains(where: { $0.id == "thr-ci-nightly" }))
        threadsVM.ownedAgentsOnly = false

        // Machine filter narrows to macbookpro2
        threadsVM.selectedMachineID = "macbookpro2"
        let machineThreads = threadsVM.filteredThreads(from: threadsVM.pagedItems)
        XCTAssertTrue(machineThreads.allSatisfy { $0.machineID == "macbookpro2" })
        threadsVM.selectedMachineID = nil

        // Pin -> Unpin reverse state
        guard let target = threadsVM.pagedItems.first(where: { $0.id == "thr-keychain" }) else {
            return XCTFail("Missing thr-keychain")
        }
        XCTAssertFalse(target.isPinned)
        let pinned = await threadsVM.togglePin(thread: target, using: client)
        XCTAssertEqual(pinned?.isPinned, true)
        let unpinned = await threadsVM.togglePin(thread: pinned!, using: client)
        XCTAssertEqual(unpinned?.isPinned, false)

        // Archive -> Unarchive reverse state
        let archived = await threadsVM.toggleArchive(thread: unpinned!, using: client)
        XCTAssertEqual(archived?.isArchived, true)
        threadsVM.filterScope = .archived
        await threadsVM.executeSearch(using: client)
        XCTAssertTrue(threadsVM.filteredThreads(from: threadsVM.pagedItems).contains(where: { $0.id == "thr-keychain" }))

        let restored = await threadsVM.toggleArchive(thread: archived!, using: client)
        XCTAssertEqual(restored?.isArchived, false)
        threadsVM.filterScope = .all
        await threadsVM.executeSearch(using: client)
        XCTAssertTrue(threadsVM.filteredThreads(from: threadsVM.pagedItems).contains(where: { $0.id == "thr-keychain" }))
    }
}
