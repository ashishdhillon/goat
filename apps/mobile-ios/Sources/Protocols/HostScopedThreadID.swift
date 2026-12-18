import Foundation

/// Host-scoped thread identity (`machineID` + `threadID`) preventing cross-machine thread collisions
/// when multiple hosts share display names or thread identifiers.
public struct HostScopedThreadID: Hashable, Sendable, Equatable, Codable, Identifiable {
    public let machineID: String
    public let threadID: String

    public var id: String { scopedKey }

    public var scopedKey: String {
        machineID.isEmpty ? threadID : "\(machineID)::\(threadID)"
    }

    public init(machineID: String, threadID: String) {
        self.machineID = machineID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.threadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses either `"<machineID>::<threadID>"` or an unscoped `"<threadID>"` (returning empty `machineID`).
    public static func parse(_ raw: String) -> HostScopedThreadID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let range = trimmed.range(of: "::") {
            let machine = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let thread = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !thread.isEmpty else { return nil }
            return HostScopedThreadID(machineID: machine, threadID: thread)
        }
        return HostScopedThreadID(machineID: "", threadID: trimmed)
    }
}
