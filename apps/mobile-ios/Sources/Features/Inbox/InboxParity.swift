import Foundation

/// RN kind chip (`InboxTabScreen.tsx` kindChips). Red-first signatures: bodies stay empty until the parity commit.
public struct InboxKindChip: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let count: Int

    public init(id: String, label: String, count: Int) {
        self.id = id
        self.label = label
        self.count = count
    }
}

public struct InboxMachineGroup: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let items: [InboxDecisionItem]

    public init(id: String, label: String, items: [InboxDecisionItem]) {
        self.id = id
        self.label = label
        self.items = items
    }
}

public enum InboxEmptyCopy {
    public static let title = ""
    public static let detail = ""
}

public func inboxKindChips(in items: [InboxDecisionItem]) -> [InboxKindChip] {
    _ = items
    return []
}

public func inboxFilterStripVisible(queueCount: Int, machineCount: Int) -> Bool {
    _ = (queueCount, machineCount)
    return false
}

public func inboxMachineGroups(
    items: [InboxDecisionItem],
    machines: [MachineSummary]
) -> [InboxMachineGroup] {
    _ = (items, machines)
    return []
}

public func inboxFilteredQueue(
    items: [InboxDecisionItem],
    machines: [MachineSummary],
    machineID: String?,
    kindID: String
) -> [InboxDecisionItem] {
    _ = (items, machines, machineID, kindID)
    return []
}

public func inboxCountLine(isPartial: Bool, queueCount: Int, waitingCount: Int) -> String? {
    _ = (isPartial, queueCount, waitingCount)
    return nil
}

public func inboxShowsModeSwitch(queueCount: Int) -> Bool {
    _ = queueCount
    return false
}

public func inboxActionLabels(for item: InboxDecisionItem) -> [String] {
    _ = item
    return []
}

public func inboxItemTitle(_ item: InboxDecisionItem) -> String {
    _ = item
    return ""
}

public func inboxKindLabel(for item: InboxDecisionItem) -> String {
    _ = item
    return ""
}

public func inboxFocusStatusLabel(position: Int, total: Int) -> String {
    _ = (position, total)
    return ""
}

public func inboxFocusShowsNext(position: Int, queueCount: Int) -> Bool {
    _ = (position, queueCount)
    return false
}

@MainActor
public final class InboxAccordion {
    public private(set) var expandedID: String?

    public init() {}

    public func toggle(_ id: String) {
        _ = id
        expandedID = nil
    }
}

@MainActor
public protocol InboxUndoScheduling: AnyObject {
    func schedule(token: UUID, fire: @escaping @MainActor () -> Void)
    func cancel(token: UUID)
}

/// Test scheduler. `fire` invokes the scheduled closure even after `cancel`, so a stale timer can be proven inert.
@MainActor
public final class ManualInboxUndoScheduler: InboxUndoScheduling {
    private var pending: [UUID: @MainActor () -> Void] = [:]

    public init() {}

    public func schedule(token: UUID, fire: @escaping @MainActor () -> Void) {
        _ = (token, fire)
    }

    public func cancel(token: UUID) {
        _ = token
    }

    public func fire(token: UUID) {
        pending[token]?()
    }

    public func fireAll() {
        let fires = Array(pending.values)
        pending.removeAll()
        fires.forEach { $0() }
    }
}

@MainActor
public final class InboxStagedApprovals {
    public private(set) var expandedID: String?
    public private(set) var undoLabels: [String: String] = [:]

    public init(scheduler: any InboxUndoScheduling) {
        _ = scheduler
    }

    public func stage(
        item: InboxDecisionItem,
        action: InboxDecisionAction,
        queue: [InboxDecisionItem],
        resolve: @escaping @MainActor (String, InboxDecisionAction) async -> Void
    ) {
        _ = (item, action, queue, resolve)
    }

    public func undo(itemID: String) {
        _ = itemID
    }

    public func flush() {}
}
