import GoatMobileiOSCore
import SwiftUI
#if canImport(GoatClientCore) && canImport(GoatPenCore) && canImport(GoatThreadFeedCore)
import GoatPenCore
import GoatThreadFeedCore
#endif

@main
struct GoatMobileiOSApp: App {
    #if canImport(UIKit)
    @UIApplicationDelegateAdaptor(GoatAppDelegate.self) private var appDelegate
    #endif

    init() {
        #if canImport(GoatClientCore) && canImport(GoatPenCore) && canImport(GoatThreadFeedCore)
        FeedReducerRegistry.shared.register(GoatFeedReducerBridge.make)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if canImport(UIKit)
            GoatAppRootView(
                client: appDelegate.bootstrap.makeDefaultCoreClient(),
                identity: appDelegate.bootstrap.identity,
                protectedDataGate: appDelegate.bootstrap.protectedDataGate,
                cutoverGate: appDelegate.bootstrap.cutoverGate
            )
            #else
            GoatAppRootView(
                client: UnconfiguredGoatCoreClient(),
                identity: .current()
            )
            #endif
        }
    }
}
