import Foundation

/// Canonical route identifiers for the remaining M4-B parity domain surface (`mediaStudio`).
/// `gitWrite`, `notes`, `memory` (lane S10) and `liveView` (PR #6546) were removed or replaced by RN routes.
public enum M4BRoute: String, CaseIterable, Identifiable, Sendable, Hashable {
    case mediaStudio = "m4b/media-studio"

    public var id: String { rawValue }

    /// Canonical deep-link / shell route path mirrored 1:1 on Android.
    public var routePath: String { rawValue }

    /// Stable Rust `M1-H2` parity domain key matching `FfiParityDomain`.
    public var domainKey: String {
        switch self {
        case .mediaStudio:
            return "media_studio"
        }
    }

    public var title: String {
        switch self {
        case .mediaStudio:
            return "Media Studio"
        }
    }

    public var subtitle: String {
        switch self {
        case .mediaStudio:
            return "Gallery, generation progress, preview, export & delete"
        }
    }

    /// SF Symbol name used by iOS shell/library entry rows.
    public var sfSymbol: String {
        switch self {
        case .mediaStudio:
            return "photo.on.rectangle.angled"
        }
    }

    /// Material Rounded icon token name mirrored on Android for parity verification.
    public var androidIconToken: String {
        switch self {
        case .mediaStudio:
            return "PhotoLibrary"
        }
    }
}

/// Immutable descriptor returned by `M4BRouteRegistry` for shell navigation & Library cards.
public struct M4BRouteDescriptor: Identifiable, Equatable, Sendable, Hashable {
    public let route: M4BRoute
    public let routePath: String
    public let domainKey: String
    public let title: String
    public let subtitle: String
    public let sfSymbol: String
    public let androidIconToken: String
    public let hasSafetyGate: Bool

    public var id: String { routePath }

    public init(
        route: M4BRoute,
        routePath: String,
        domainKey: String,
        title: String,
        subtitle: String,
        sfSymbol: String,
        androidIconToken: String,
        hasSafetyGate: Bool
    ) {
        self.route = route
        self.routePath = routePath
        self.domainKey = domainKey
        self.title = title
        self.subtitle = subtitle
        self.sfSymbol = sfSymbol
        self.androidIconToken = androidIconToken
        self.hasSafetyGate = hasSafetyGate
    }
}

/// Dependency container bundling the remaining M4-B domain client protocol (`mediaStudio`).
public struct M4BParityClients: Sendable {
    public let mediaStudio: any MediaStudioClientProtocol

    public init(
        mediaStudio: any MediaStudioClientProtocol
    ) {
        self.mediaStudio = mediaStudio
    }

    /// Deterministic in-memory preview clients matching Rust M1-H2 invariants for offline/preview shells.
    public static func preview(isOffline: Bool = false) -> M4BParityClients {
        M4BParityClients(
            mediaStudio: PreviewMediaStudioClient(isOffline: isOffline)
        )
    }
}

/// Static route registry seam for the remaining M4-B surface (`mediaStudio`).
public enum M4BRouteRegistry {
    /// Fixed canonical order of the remaining M4-B parity domain surfaces.
    public static let allRoutes: [M4BRoute] = [
        .mediaStudio,
    ]

    /// Descriptors for every remaining M4-B route in canonical order.
    public static let descriptors: [M4BRouteDescriptor] = allRoutes.map { route in
        M4BRouteDescriptor(
            route: route,
            routePath: route.routePath,
            domainKey: route.domainKey,
            title: route.title,
            subtitle: route.subtitle,
            sfSymbol: route.sfSymbol,
            androidIconToken: route.androidIconToken,
            hasSafetyGate: false
        )
    }

    /// Look up the metadata descriptor for a route.
    public static func descriptor(for route: M4BRoute) -> M4BRouteDescriptor {
        descriptors.first { $0.route == route } ?? M4BRouteDescriptor(
            route: route,
            routePath: route.routePath,
            domainKey: route.domainKey,
            title: route.title,
            subtitle: route.subtitle,
            sfSymbol: route.sfSymbol,
            androidIconToken: route.androidIconToken,
            hasSafetyGate: false
        )
    }

    /// Resolve a canonical route path (trimmed, optional leading slash tolerated).
    public static func resolve(path: String) -> M4BRoute? {
        let normalized = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        return allRoutes.first { $0.routePath == normalized }
    }

    /// Resolve a route by its Rust `M1-H2` domain key (`media_studio`).
    public static func resolve(domainKey: String) -> M4BRoute? {
        let normalized = domainKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allRoutes.first { $0.domainKey == normalized }
    }

    /// Returns `true` when `path` belongs to the remaining M4-B surface.
    public static func handles(path: String) -> Bool {
        resolve(path: path) != nil
    }
}
