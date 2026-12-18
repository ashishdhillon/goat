import Foundation

/// Parsed deep-link destination accepted by `GoatMobileiOSApp` (`onOpenURL`) and `WorkspaceShellView`.
public enum GoatDeepLinkDestination: Sendable, Equatable {
    case pairing(rawURL: String)
    case thread(HostScopedThreadID)
    case tab(WorkspaceTab)
    case m4a(M4ARoute)
    case m4b(M4BRoute)
    case m4c(M4CRoute)
}

/// Fail-closed deep link router covering pairing URLs (including legacy `goat://` & `t3code://` QR links),
/// host-scoped threads, workspace tabs, and ALL M4-A / M4-B / M4-C routes.
public enum GoatDeepLinkRouter {
    public static let primarySchemes: Set<String> = [
        "goat2",
        "goat2-dev",
        "goat2-preview",
        "goat2-native",
        "goat2-native-dev",
    ]

    public static func resolve(url: URL) -> GoatDeepLinkDestination? {
        resolve(urlString: url.absoluteString)
    }

    public static func resolve(urlString raw: String) -> GoatDeepLinkDestination? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !lowered.contains("%2e"),
              !lowered.contains("%5c"),
              !lowered.contains("%00"),
              !trimmed.contains("\0") else {
            return nil
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              components.user == nil,
              components.password == nil else {
            return nil
        }
        let decodedPath = components.path
        if decodedPath.contains("..") || decodedPath.contains("\\") || decodedPath.contains("\0") {
            return nil
        }

        // 1. Pairing links across both current and legacy QR schemes (`pairing.ts:7-15`).
        if PairingParser.pairingLinkSchemes.contains(scheme) {
            let host = components.host?.lowercased() ?? ""
            let hasPairingParam = components.queryItems?.contains(where: { $0.name == PairingParser.mobilePairingURLParam }) ?? false
            if host == "pair" || hasPairingParam {
                return .pairing(rawURL: trimmed)
            }
        }

        guard primarySchemes.contains(scheme) else {
            return nil
        }

        // 2. M4-C canonical routes (`goat2://settings`, `goat2://diagnostics`, etc.).
        if let m4cRoute = M4CRouteRegistry.resolve(uriOrPath: trimmed) {
            return .m4c(m4cRoute)
        }

        // 3. M4-A canonical routes (`goat2://diff`, `goat2://files`, `goat2://terminal`, `goat2://prs`).
        if let m4aRoute = M4ARouteRegistry.resolve(uriOrPath: trimmed) {
            return .m4a(m4aRoute)
        }

        let host = components.host?.lowercased() ?? ""
        let pathParts = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        // 4. M4-B parity routes (`goat2://git-write`, `goat2://notes`, `goat2://memory`, `goat2://media-studio`, `goat2://live-view`).
        if let m4bRoute = resolveM4BSlug(host) {
            return .m4b(m4bRoute)
        }
        if host == "m4b", let slug = pathParts.first, let m4bRoute = resolveM4BSlug(slug.lowercased()) {
            return .m4b(m4bRoute)
        }

        // 5. Host-scoped thread deep link:
        //    - `goat2://thread/<threadId>?machineId=<machineId>`
        //    - `goat2://thread/<machineId>/<threadId>`
        if host == "thread" || host == "threads" {
            if pathParts.isEmpty {
                return .tab(.threads)
            }
            if pathParts.count == 2 {
                guard !pathParts.contains("."), !pathParts.contains("..") else { return nil }
                let scoped = HostScopedThreadID(machineID: pathParts[0], threadID: pathParts[1])
                return scoped.threadID.isEmpty ? nil : .thread(scoped)
            }
            if pathParts.count == 1 {
                guard pathParts[0] != ".", pathParts[0] != ".." else { return nil }
                let machineID = components.queryItems?
                    .first(where: { $0.name == "machineId" || $0.name == "environmentId" })?
                    .value ?? ""
                guard !machineID.contains(".."), !machineID.contains("\\"), !machineID.contains("/") else {
                    return nil
                }
                let scoped = HostScopedThreadID(machineID: machineID, threadID: pathParts[0])
                return scoped.threadID.isEmpty ? nil : .thread(scoped)
            }
            return nil
        }

        // 6. Workspace tabs.
        switch host {
        case "bots":
            return .tab(.bots)
        case "inbox":
            return .tab(.inbox)
        case "library":
            return .tab(.library)
        default:
            return nil
        }
    }

    private static func resolveM4BSlug(_ slug: String) -> M4BRoute? {
        switch slug {
        case "git-write", "git_write", "git":
            return .gitWrite
        case "notes":
            return .notes
        case "memory":
            return .memory
        case "media-studio", "media_studio", "media":
            return .mediaStudio
        case "live-view", "live_view", "live":
            return .liveView
        default:
            return M4BRouteRegistry.resolve(path: "m4b/\(slug)")
        }
    }
}
