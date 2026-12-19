import Foundation
import Observation

/// Scoped observable main-actor bridge mirroring active inline decision mutations per `(machine, thread)`
/// scope so concurrent hosts sharing a `decisionID` never prematurely unlock each other while still
/// disabling controls in `ThreadMessageCardView` when called from `ThreadDetailView`'s 5-arg init.
@Observable
@MainActor
internal final class ThreadDecisionInFlightBridge {
    static let shared = ThreadDecisionInFlightBridge()
    private(set) var activeScopesByDecisionID: [String: Set<String>] = [:]

    private init() {}

    func isDecisionInFlight(_ decisionID: String, scopeKey: String? = nil) -> Bool {
        guard let scopes = activeScopesByDecisionID[decisionID], !scopes.isEmpty else {
            return false
        }
        if let scopeKey {
            return scopes.contains(scopeKey)
        }
        return true
    }

    func begin(_ decisionID: String, scopeKey: String) {
        activeScopesByDecisionID[decisionID, default: []].insert(scopeKey)
    }

    func end(_ decisionID: String, scopeKey: String) {
        guard var scopes = activeScopesByDecisionID[decisionID] else { return }
        scopes.remove(scopeKey)
        if scopes.isEmpty {
            activeScopesByDecisionID.removeValue(forKey: decisionID)
        } else {
            activeScopesByDecisionID[decisionID] = scopes
        }
    }
}
