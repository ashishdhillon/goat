import Foundation
import SwiftUI

/// Canonical route identifiers for GOAT 2 Native M4-A developer surfaces
/// (Diff Viewer, Files Browser, Terminal, Pull Requests), mirroring `M4BRoute` & `M4CRoute`.
public enum M4ARoute: String, CaseIterable, Identifiable, Sendable, Hashable {
    case diffViewer = "m4a/diff-viewer"
    case filesBrowser = "m4a/files-browser"
    case terminal = "m4a/terminal"
    case pullRequests = "m4a/pull-requests"

    public var id: String { rawValue }
    public var routePath: String { rawValue }

    public var title: String {
        switch self {
        case .diffViewer: return "Diff Viewer"
        case .filesBrowser: return "Files Browser"
        case .terminal: return "Terminal"
        case .pullRequests: return "Pull Requests"
        }
    }

    public var subtitle: String {
        switch self {
        case .diffViewer: return "Working tree & branch diffs with review state"
        case .filesBrowser: return "Workspace file tree, preview & symbol search"
        case .terminal: return "Multi-session PTY shell & quick keys"
        case .pullRequests: return "Open reviews, CI checks & merge gates"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .diffViewer: return "doc.text.magnifyingglass"
        case .filesBrowser: return "folder"
        case .terminal: return "terminal"
        case .pullRequests: return "arrow.triangle.pull"
        }
    }
}

public struct M4ARouteDescriptor: Identifiable, Equatable, Sendable, Hashable {
    public let route: M4ARoute
    public let routePath: String
    public let title: String
    public let subtitle: String
    public let sfSymbol: String

    public var id: String { routePath }

    public init(route: M4ARoute) {
        self.route = route
        self.routePath = route.routePath
        self.title = route.title
        self.subtitle = route.subtitle
        self.sfSymbol = route.sfSymbol
    }
}

/// Canonical route registry for M4-A developer surfaces (disjoint from M4-B & M4-C).
public enum M4ARouteRegistry {
    public static let allRoutes: [M4ARoute] = [
        .diffViewer,
        .filesBrowser,
        .terminal,
        .pullRequests,
    ]

    public static let descriptors: [M4ARouteDescriptor] = allRoutes.map(M4ARouteDescriptor.init)

    private static let allowedSchemes: Set<String> = [
        "goat2",
        "goat2-native",
        "goat2-native-dev",
    ]

    public static func descriptor(for route: M4ARoute) -> M4ARouteDescriptor {
        M4ARouteDescriptor(route: route)
    }

    public static func resolve(path raw: String) -> M4ARoute? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        switch normalized {
        case "m4a/diff-viewer", "diff", "diff-viewer":
            return .diffViewer
        case "m4a/files-browser", "files", "files-browser":
            return .filesBrowser
        case "m4a/terminal", "terminal":
            return .terminal
        case "m4a/pull-requests", "prs", "pull-requests":
            return .pullRequests
        default:
            return nil
        }
    }

    public static func resolve(uriOrPath raw: String) -> M4ARoute? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("%"),
              !trimmed.contains("\\"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              trimmed.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F }) else {
            return nil
        }
        if trimmed.hasPrefix("/m4a/") || trimmed.hasPrefix("m4a/") {
            return resolve(path: trimmed)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              allowedSchemes.contains(scheme),
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.fragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              let host = components.host?.lowercased() else {
            return nil
        }
        return resolve(path: host)
    }

    public static func handles(path: String) -> Bool {
        resolve(path: path) != nil
    }
}
