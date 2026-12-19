import Foundation

public enum FilesBrowserLoadState: Sendable, Equatable {
    case idle
    case loading
    case loaded(FilesSnapshot)
    case failed(String)
}

public enum FilePreviewLoadState: Sendable, Equatable {
    case idle
    case loading
    case loaded(FilePreviewResult)
    case failed(String)
}

public struct FileBreadcrumbItem: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { path }
    public let path: String
    public let title: String

    public init(path: String, title: String) {
        self.path = path
        self.title = title
    }

    public static func breadcrumbs(for directoryPath: String) -> [FileBreadcrumbItem] {
        var result = [FileBreadcrumbItem(path: "", title: "Workspace")]
        let parts = directoryPath.split(separator: "/").map(String.init)
        var current = ""
        for part in parts {
            current = current.isEmpty ? part : "\(current)/\(part)"
            result.append(FileBreadcrumbItem(path: current, title: part))
        }
        return result
    }
}

/// Fail-closed workspace path validator rejecting absolute paths, traversal segments, backslashes, and NUL bytes.
public enum WorkspacePathValidator {
    public static func validateRelativePath(_ path: String, allowEmpty: Bool) -> String? {
        if path.isEmpty {
            return allowEmpty ? nil : "Path cannot be empty."
        }
        if path.contains("\0")
            || path.contains("\\")
            || path.hasPrefix("/")
            || path.split(separator: "/").contains("..") {
            return "Invalid workspace path '\(path)': traversal rejected."
        }
        return nil
    }
}

/// RN `apps/mobile/src/lib/newFolder.ts:45-79` normalizes nested folder names.
enum NewFolderPath {
    static func normalize(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("/"), !value.hasPrefix("\\"), !value.hasPrefix("~") else { return nil }
        let characters = Array(value)
        if characters.count >= 2, characters[0].isLetter, characters[1] == ":" { return nil }
        let parts = value.replacingOccurrences(of: "\\", with: "/").split(separator: "/").filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains(".."), !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return parts.joined(separator: "/")
    }
}
