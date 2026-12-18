import Foundation
import XCTest
@testable import GoatMobileiOSCore

final class BotsAndThreadsTests: XCTestCase {
    @MainActor
    func testBotsSearchOwnedAgentsOnlyFilterAndQuickPromptLaunch() async {
        let client = PreviewGoatCoreClient()
        let botsVM = BotsViewModel()
        let bots = PreviewGoatCoreFixtures.sampleBots

        XCTAssertEqual(botsVM.filteredBots(from: bots).count, 3)
        XCTAssertEqual(botsVM.activeWorkingCount(in: bots), 1)
        XCTAssertEqual(botsVM.scheduledCount(in: bots), 2)

        // OwnedAgentsOnly filters out shared Release Watcher bot
        botsVM.ownedAgentsOnly = true
        let owned = botsVM.filteredBots(from: bots)
        XCTAssertEqual(owned.count, 2)
        XCTAssertTrue(owned.allSatisfy(\.isOwnedAgent))

        // Search matches schedule cadence too
        botsVM.ownedAgentsOnly = false
        botsVM.searchQuery = "Every 30m"
        XCTAssertEqual(botsVM.filteredBots(from: bots).map(\.id), ["bot-main"])

        // Quick-prompt empty guard + valid launch creating new thread
        botsVM.beginQuickLaunch(for: bots[0])
        botsVM.quickPromptText = "   "
        let failedLaunch = await botsVM.submitQuickLaunch(using: client)
        XCTAssertNil(failedLaunch)
        if case .failed(let msg) = botsVM.quickLaunchState {
            XCTAssertTrue(msg.contains("prompt"))
        } else {
            XCTFail("Expected failed launch for empty prompt")
        }

        botsVM.quickPromptText = "Run full iOS simulator verification"
        let created = await botsVM.submitQuickLaunch(using: client)
        XCTAssertNotNil(created)
        XCTAssertEqual(created?.runState, .running)
        XCTAssertNil(botsVM.launchingBot)
    }

    @MainActor
    func testThreadsPagingMachineFilterPinAndArchiveThroughTheNewList() async {
        let client = PreviewGoatCoreClient()
        let threadsVM = ThreadListFixtures.viewModel()
        let first = try? await client.loadWorkspaceSnapshot()
        guard let snapshot = first else { return XCTFail("Missing preview snapshot") }

        // Older threads page in after the snapshot's first page without duplicates.
        XCTAssertTrue(threadsVM.hasOlderThreads(snapshot: snapshot))
        await threadsVM.loadOlderThreads(snapshot: snapshot, client: client)
        XCTAssertFalse(threadsVM.hasOlderThreads(snapshot: snapshot))
        let all = threadsVM.allThreads(snapshot: snapshot)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)

        // The machine filter narrows the list to one machine.
        threadsVM.selectMachine("macbookpro2")
        let machineRows = threadsVM.layout(threads: all, selectedThreadID: nil).rows
        XCTAssertFalse(machineRows.isEmpty)
        XCTAssertTrue(machineRows.allSatisfy { $0.thread.machineID == "macbookpro2" })
        threadsVM.resetFilters()

        // Pin and archive run through the base client and leave the archived row out of the list.
        guard let row = threadsVM.layout(threads: all, selectedThreadID: nil).rows.first(where: { $0.id == "thr-keychain" }) else {
            return XCTFail("Missing thr-keychain")
        }
        let destinations = ThreadsTabDestinations(openMachines: {}, addConnection: {})
        await threadsVM.perform(.pin, on: row, client: client, destinations: destinations, refresh: {})
        let pinned = try? await client.loadWorkspaceSnapshot()
        XCTAssertEqual(pinned?.threads.first { $0.id == "thr-keychain" }?.isPinned, true)
        await threadsVM.perform(.archive, on: row, client: client, destinations: destinations, refresh: {})
        let archived = (try? await client.loadWorkspaceSnapshot())?.threads ?? []
        XCTAssertFalse(threadsVM.layout(threads: archived, selectedThreadID: nil).rows.contains { $0.id == "thr-keychain" })
        XCTAssertNil(threadsVM.alert)
    }
}
