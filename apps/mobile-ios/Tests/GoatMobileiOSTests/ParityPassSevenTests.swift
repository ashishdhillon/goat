import Foundation
import XCTest
@testable import GoatMobileiOSCore

/// Parity pass 7 rows for the GOAT Bot screen, its Home sheet, the Decision inbox and the Bots tab.
@MainActor
final class ParityPassSevenTests: XCTestCase {
    private func appWorkspace() async -> WorkspaceViewModel {
        let navigator = GoatNavigator(registry: GoatDestinationRegistry(), effects: .none, onUnregisteredRoute: { route in
            XCTFail("Unregistered route \(route.name.rawValue)")
        })
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview, navigator: navigator)
        GoatAppDestinations.register(into: navigator.registry, workspace: workspace)
        await workspace.refresh()
        return workspace
    }

    private func navigation(_ workspace: WorkspaceViewModel) -> GoatBotFullNavigation {
        GoatBotRouteScreen.navigation(workspace: workspace, state: GoatBotRouteState(), openURL: { _ in })
    }

    /// P7T1a-04: an artifact row opens the artifact viewer on its machine (RN GoatBotNativeFeed.tsx:690-698).
    func testArtifactRowOpensTheArtifactViewer() async throws {
        let workspace = await appWorkspace()
        XCTAssertTrue(workspace.navigator.canOpen(.artifactViewer))
        navigation(workspace).openArtifact(GoatBotFullFixtures.artifact)
        let route = try XCTUnwrap(workspace.navigator.path.last)
        guard case .artifactViewer(let params) = route else { return XCTFail("Expected the artifact viewer, got \(route)") }
        let viewer = try XCTUnwrap(ArtifactViewerDestination.viewerRoute(from: params))
        XCTAssertEqual(viewer.artifactID, "art-release-notes")
        XCTAssertEqual(viewer.machineID, "mac-studio")
        XCTAssertEqual(viewer.machineLabel, "mac-studio")
        XCTAssertEqual(viewer.version, 3)
    }

    /// RN opens nothing without the chat's machine (environmentId === null).
    func testArtifactOnAnUnknownMachineOpensNothing() async {
        let workspace = await appWorkspace()
        let stray = GoatBotArtifactRef(artifactID: "a", title: "A", version: nil, machineLabel: "not-a-machine")
        navigation(workspace).openArtifact(stray)
        XCTAssertEqual(workspace.navigator.path, [])
    }

    /// Review round 1 (P1): a machine id on the artifact is the machine it opens on, whatever the label says.
    func testArtifactMachineIDWinsOverItsLabel() async throws {
        let workspace = await appWorkspace()
        let machines = try XCTUnwrap(workspace.snapshot?.machines)
        XCTAssertGreaterThan(machines.count, 1)
        let other = machines[1]
        let ref = GoatBotArtifactRef(artifactID: "a", title: "A", version: nil, machineLabel: machines[0].name, machineID: other.id)
        navigation(workspace).openArtifact(ref)
        guard case .artifactViewer(let params)? = workspace.navigator.path.last else { return XCTFail("Expected the viewer") }
        XCTAssertEqual(ArtifactViewerDestination.viewerRoute(from: params)?.machineID, other.id)
    }

    /// Review round 1 (P1): without an id, a label two machines share opens nothing rather than the wrong machine.
    func testArtifactLabelSharedByTwoMachinesOpensNothing() {
        let a = MachineSummary(id: "m1", name: "studio", transportLabel: "LAN", status: .online, activeThreadCount: 0)
        let b = MachineSummary(id: "m2", name: "studio", transportLabel: "LAN", status: .online, activeThreadCount: 0)
        let ref = GoatBotArtifactRef(artifactID: "a", title: "A", version: nil, machineLabel: "studio")
        XCTAssertNil(GoatBotRouteScreen.artifactMachine(ref, machines: [a, b]))
        XCTAssertEqual(GoatBotRouteScreen.artifactMachine(ref, machines: [a])?.id, "m1")
        XCTAssertNil(GoatBotRouteScreen.artifactMachine(
            GoatBotArtifactRef(artifactID: "a", title: "A", version: nil, machineLabel: "studio", machineID: "gone"),
            machines: [a]
        ))
    }

    /// Review round 1 (P2): a named machine that does not list the bot reads as unavailable, even when another machine
    /// lists the same id (RN useMobileBotRoster.ts:571-576, GoatBotRouteScreen.tsx:266-273).
    func testBotOnlyOnAnotherMachineIsUnavailable() async throws {
        let member = try XCTUnwrap(GoatBotFullFixtures.bots.last)
        let viewModel = GoatBotFullViewModel(service: ScriptedGoatBotService())
        viewModel.requestedBotID = member.id
        viewModel.requestedMachineName = "not-\(member.machineName)"
        await viewModel.start()
        XCTAssertNil(viewModel.bot)
        XCTAssertTrue(viewModel.botUnavailable)
        XCTAssertFalse(viewModel.showsChatChrome)
    }

    /// P7T1a-05: the Channels action shows only when SettingsChannels can open (RN MobileBotWork.tsx:722).
    func testChannelsActionFollowsTheRegistry() async {
        let workspace = await appWorkspace()
        XCTAssertEqual(navigation(workspace).channelsAvailable(), workspace.navigator.canOpen(.settingsChannels))
        let bare = GoatBotRouteScreen.navigation(
            workspace: WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview),
            state: GoatBotRouteState(),
            openURL: { _ in }
        )
        XCTAssertFalse(bare.channelsAvailable())
        let viewModel = GoatBotFullViewModel(service: PreviewGoatBotFullService(), navigation: bare)
        XCTAssertFalse(viewModel.showsChannelsAction)
    }

    /// P7T1a-08: Pair a machine pushes Add Environment with intent hub (RN SettingsDecisionInboxRouteScreen.tsx:87).
    func testPairMachinePushesAddEnvironmentWithIntentHub() async throws {
        let workspace = await appWorkspace()
        let pair = try XCTUnwrap(DecisionInboxRouteScreen.pairMachine(workspace.navigator))
        pair()
        XCTAssertEqual(workspace.navigator.path.last,
                       GoatRoute.settingsPageRoute(.settingsEnvironmentNew, GoatRouteParams(["intent": "hub"])))
        XCTAssertFalse(workspace.navigator.isSettingsOpen)
    }

    /// P7T1a-13: a member with no session thread opens on the roster's machine (RN BotsTabScreen.tsx:500-510); a
    /// member with a thread, and the main bot, carry no machine.
    func testMemberWithoutAThreadCarriesTheRosterMachine() {
        XCTAssertEqual(BotsOpenRouting.goatBotRoute(kind: .member, botID: "bot-review", hasSessionThread: false, rosterMachineID: "macmini"),
                       .goatBot(botId: "bot-review", rosterEnvironmentId: "macmini"))
        XCTAssertEqual(BotsOpenRouting.goatBotRoute(kind: .member, botID: "bot-review", hasSessionThread: true, rosterMachineID: "macmini"),
                       .goatBot(botId: "bot-review"))
        XCTAssertEqual(BotsOpenRouting.goatBotRoute(kind: .main, botID: "bot-goat", hasSessionThread: false, rosterMachineID: "macmini"),
                       .goatBot(botId: nil))
    }

    /// The GoatBot screen honours that machine: of two bots with the same id it opens the one on the named machine.
    func testRequestedMachinePicksTheBotOnThatMachine() async throws {
        let base = try XCTUnwrap(GoatBotFullFixtures.bots.last)
        let twin = GoatBotFullBot(
            id: base.id, name: base.name, machineName: "laptop", isConnected: true, chats: base.chats,
            chatTabsSupported: base.chatTabsSupported, isMain: false, acceptsAttachments: base.acceptsAttachments,
            maxUploadBytes: base.maxUploadBytes
        )
        let service = ScriptedGoatBotService(bots: GoatBotFullFixtures.bots + [twin])
        let viewModel = GoatBotFullViewModel(service: service)
        viewModel.requestedBotID = base.id
        viewModel.requestedMachineName = "laptop"
        await viewModel.start()
        XCTAssertEqual(viewModel.bot?.machineName, "laptop")
    }
}
