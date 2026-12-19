import Foundation

public enum NewTaskWorkspaceMode: String, Codable, Sendable, Equatable {
    case local
    case worktree
}

/// Mirrors RN's decision before attempting a source-control write.
public func shouldCheckoutNewTaskBranch(
    branchIsCurrent: Bool,
    branchWorktreePath: String?,
    workspaceMode: NewTaskWorkspaceMode
) -> Bool {
    workspaceMode == .local && !branchIsCurrent && (branchWorktreePath?.isEmpty ?? true)
}

/// Uses the remote's authoritative name, falling back to the shared Git rule.
public func newTaskLocalBranchName(name: String, isRemote: Bool, remoteName: String?) -> String {
    guard isRemote else { return name }
    if let remoteName, !remoteName.isEmpty {
        let prefix = remoteName + "/"
        if name.hasPrefix(prefix) { return String(name.dropFirst(prefix.count)) }
    }
    guard let separator = name.firstIndex(of: "/"), separator != name.startIndex else { return name }
    let suffix = name.index(after: separator)
    return suffix == name.endIndex ? name : String(name[suffix...])
}
