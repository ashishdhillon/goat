import Foundation

/// Outcome report produced by `LegacyExpoSecureStoreMigrator` during M5 cutover or manual retry.
public struct KeychainCutoverReport: Sendable, Equatable {
    public let migratedKeys: [String]
    public let preservedExistingNativeKeys: [String]
    public let postponedKeys: [String]
    public let skippedNotPresentCount: Int
    public let protectedDataReady: Bool

    public init(
        migratedKeys: [String],
        preservedExistingNativeKeys: [String] = [],
        postponedKeys: [String],
        skippedNotPresentCount: Int,
        protectedDataReady: Bool
    ) {
        self.migratedKeys = migratedKeys
        self.preservedExistingNativeKeys = preservedExistingNativeKeys
        self.postponedKeys = postponedKeys
        self.skippedNotPresentCount = skippedNotPresentCount
        self.protectedDataReady = protectedDataReady
    }

    public var isCleanInstall: Bool {
        protectedDataReady && migratedKeys.isEmpty && preservedExistingNativeKeys.isEmpty && postponedKeys.isEmpty
    }

    public var summaryText: String {
        if !protectedDataReady {
            return "Waiting for iPhone unlock before reading Keychain items."
        }
        if !postponedKeys.isEmpty {
            return "Postponed \(postponedKeys.count) Keychain item(s) until device unlock."
        }
        if migratedKeys.isEmpty && preservedExistingNativeKeys.isEmpty {
            return "No legacy Expo Keychain items found (clean native state)."
        }
        if migratedKeys.isEmpty {
            return "Verified \(preservedExistingNativeKeys.count) existing native Keychain item(s)."
        }
        return "Migrated \(migratedKeys.count) Keychain item(s) to native storage."
    }
}

/// Presentation state for the Keychain Cutover Migration banner.
public enum KeychainCutoverMigrationState: Sendable, Equatable {
    case idle
    case waitingForDeviceUnlock
    case migrating
    case completed(KeychainCutoverReport)
    case postponed(KeychainCutoverReport)
    case failed(String)

    public var needsAttentionBanner: Bool {
        switch self {
        case .waitingForDeviceUnlock, .postponed, .failed:
            return true
        case .completed(let report):
            return !report.migratedKeys.isEmpty
        case .idle, .migrating:
            return false
        }
    }

    public var statusLabel: String {
        switch self {
        case .idle:
            return "Not checked"
        case .waitingForDeviceUnlock:
            return "Locked"
        case .migrating:
            return "Migrating"
        case .completed(let report):
            if report.isCleanInstall { return "Clean" }
            if !report.migratedKeys.isEmpty { return "Migrated (\(report.migratedKeys.count))" }
            return "Verified (\(report.preservedExistingNativeKeys.count))"
        case .postponed(let report):
            return "Postponed (\(report.postponedKeys.count))"
        case .failed:
            return "Action required"
        }
    }
}

/// Serializes cutover migrations and enforces strict dependency-first Keychain migration:
/// 1. Validates Pen node IDs (`^[a-z2-7]{25}[aeimquy4]$`).
/// 2. Discovers and migrates leaf dependencies first (`goat.pen.key.*`, `goat.mobile.cloud.noiseKey.v1`,
///    chunked Cloud v2 metadata parts, sharded credentials/DPoP tokens, and offline outbox DEKs).
/// 3. Respects authoritative local catalog metadata removals, falling back to v1 monolith or `goat.connections` v0
///    only when authoritative metadata is absent.
/// 4. Publishes parent records, then headers & indexes LAST using atomic insert-only `addIfAbsent`.
public actor LegacyExpoSecureStoreMigrator {
    public struct MigrationKeySpec: Sendable, Equatable {
        public let key: String
        public let namespace: LegacySecureStoreNamespace
        public let required: Bool

        public init(key: String, namespace: LegacySecureStoreNamespace, required: Bool = false) {
            self.key = key
            self.namespace = namespace
            self.required = required
        }
    }

    public static let defaultStaticInventory: [MigrationKeySpec] = [
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.phoneIdentityV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.homeTokenV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudNoiseKeyV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudRoomKeyV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudEntitlementV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudDpopProofKey, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudRelayAccessTokens, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.penPushRegistrations, namespace: .migratingStorage),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.agentAwarenessRegistration, namespace: .migratingStorage),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.displayCacheKeyV1, namespace: .nativeSecretStore),
        MigrationKeySpec(key: LegacyExpoSecureStoreKeys.voiceEnvironmentGrantV1, namespace: .nativeSecretStore),
    ]

    public nonisolated let reader: LegacyExpoSecureStoreReader
    public nonisolated let protectedDataGate: ProtectedDataGate
    public nonisolated let staticInventory: [MigrationKeySpec]
    private let localCatalogMetadataProvider: any LocalCatalogMetadataProvider
    private let shardedSecretKeysProvider: (@Sendable () -> [String])?

    public init(
        reader: LegacyExpoSecureStoreReader,
        protectedDataGate: ProtectedDataGate,
        staticInventory: [MigrationKeySpec] = LegacyExpoSecureStoreMigrator.defaultStaticInventory,
        localCatalogMetadataProvider: any LocalCatalogMetadataProvider = SQLiteHotShellCatalogMetadataProvider(),
        shardedSecretKeysProvider: (@Sendable () -> [String])? = nil
    ) {
        self.reader = reader
        self.protectedDataGate = protectedDataGate
        self.staticInventory = staticInventory
        self.localCatalogMetadataProvider = localCatalogMetadataProvider
        self.shardedSecretKeysProvider = shardedSecretKeysProvider
    }

    public nonisolated var isProtectedDataAvailableNow: Bool {
        protectedDataGate.isCurrentlyUnlockedNow
    }

    public func runMigration(waitForUnlock: Bool = false) async -> KeychainCutoverMigrationState {
        if !protectedDataGate.isCurrentlyUnlockedNow {
            if !waitForUnlock {
                return .waitingForDeviceUnlock
            }
            do {
                try await protectedDataGate.waitUntilAvailable()
            } catch is CancellationError {
                return .waitingForDeviceUnlock
            } catch {
                return .failed(error.localizedDescription)
            }
            guard protectedDataGate.isCurrentlyUnlockedNow else {
                return .waitingForDeviceUnlock
            }
        }

        let planner = LegacyExpoSecureStorePlanBuilder(
            reader: reader,
            staticInventory: staticInventory,
            localCatalogMetadataProvider: localCatalogMetadataProvider,
            shardedSecretKeysProvider: shardedSecretKeysProvider
        )
        let orderedSpecs: [MigrationKeySpec]
        switch planner.buildDependencyOrderedPlan() {
        case .success(let specs):
            orderedSpecs = specs
        case .postponed(let key):
            return .postponed(
                KeychainCutoverReport(
                    migratedKeys: [],
                    preservedExistingNativeKeys: [],
                    postponedKeys: [key],
                    skippedNotPresentCount: 0,
                    protectedDataReady: false
                )
            )
        case .failure(let message):
            return .failed(message)
        }

        var migrated: [String] = []
        var preserved: [String] = []
        var postponed: [String] = []
        var skipped = 0

        for spec in orderedSpecs {
            guard protectedDataGate.isCurrentlyUnlockedNow else {
                postponed.append(spec.key)
                return .postponed(
                    KeychainCutoverReport(
                        migratedKeys: migrated,
                        preservedExistingNativeKeys: preserved,
                        postponedKeys: postponed,
                        skippedNotPresentCount: skipped,
                        protectedDataReady: false
                    )
                )
            }
            do {
                let outcome = try reader.migrateKeyToNativeStorage(
                    forKey: spec.key,
                    namespace: spec.namespace,
                    authMode: .noAuth,
                    overwriteExistingNative: false
                )
                switch outcome {
                case .migrated:
                    migrated.append(spec.key)
                case .alreadyPresentInNative:
                    preserved.append(spec.key)
                case .notPresent:
                    if spec.required {
                        return .failed("Incomplete Keychain migration: required item \(spec.key) is missing.")
                    }
                    skipped += 1
                case .postponedInteractionNotAllowed:
                    postponed.append(spec.key)
                    return .postponed(
                        KeychainCutoverReport(
                            migratedKeys: migrated,
                            preservedExistingNativeKeys: preserved,
                            postponedKeys: postponed,
                            skippedNotPresentCount: skipped,
                            protectedDataReady: false
                        )
                    )
                }
            } catch {
                return .failed("Migration failed for \(spec.key): \(error.localizedDescription)")
            }
        }

        guard protectedDataGate.isCurrentlyUnlockedNow else {
            return .waitingForDeviceUnlock
        }

        return .completed(
            KeychainCutoverReport(
                migratedKeys: migrated,
                preservedExistingNativeKeys: preserved,
                postponedKeys: postponed,
                skippedNotPresentCount: skipped,
                protectedDataReady: true
            )
        )
    }
}
