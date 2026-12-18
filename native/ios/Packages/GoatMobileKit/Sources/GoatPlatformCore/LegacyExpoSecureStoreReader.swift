import Foundation
import Security

/// Consolidated `expo-secure-store@58.0.2` Keychain reader and cutover migration helper shared by
/// RN (`GoatPlatformCore`) and standalone native iOS (`apps/mobile-ios`).
///
/// Preserves:
/// - Exact `kSecAttrAccount` + `kSecAttrGeneric` (`Data(key.utf8)`) slot lookups
/// - `["app:no-auth", "app"]` service search order and `.whenUnlockedThisDeviceOnly` preservation
/// - `ProtectedDataGate` locking, `migratingStorage` `t3code.*` alias/tombstone support,
///   atomic `addIfAbsent` migration, and explicit opt-in deletion (`delete(forKey:)` & `deleteItem`).
public final class LegacyExpoSecureStoreReader: Sendable {
  public static let defaultLegacyServiceBase = "app"
  public static let defaultNativeService = "si.goat.goat2.native.secure-store.v1"
  public static let defaultServices: [String] = ["app:no-auth", "app"]
  public static let authenticatedServices: [String] = ["app:auth", "app:no-auth", "app"]
  public static let deviceOnlyKeys: Set<String> = LegacyExpoSecureStoreKeys.deviceOnlyKeys

  public let legacyServiceBase: String
  public let nativeService: String
  public let accessGroup: String?
  public let services: [String]
  private let backend: any KeychainStorageBackend
  private let lowLevelClient: (any LegacySecureStoreKeychainClient)?
  private let protectedDataGate: ProtectedDataGate?

  /// Primary native iOS initializer with `ProtectedDataGate` and structured `KeychainStorageBackend`.
  public init(
    legacyServiceBase: String = LegacyExpoSecureStoreReader.defaultLegacyServiceBase,
    nativeService: String = LegacyExpoSecureStoreReader.defaultNativeService,
    accessGroup: String? = nil,
    backend: any KeychainStorageBackend = SecurityFrameworkKeychainBackend(),
    protectedDataGate: ProtectedDataGate
  ) {
    self.legacyServiceBase = legacyServiceBase
    self.nativeService = nativeService
    self.accessGroup = accessGroup
    self.services = ["\(legacyServiceBase):no-auth", legacyServiceBase]
    self.backend = backend
    self.lowLevelClient = nil
    self.protectedDataGate = protectedDataGate
  }

  /// Compatibility initializer for `GoatPlatformCore` / RN callers using `LegacySecureStoreKeychainClient`.
  public init(
    accessGroup: String? = nil,
    services: [String] = LegacyExpoSecureStoreReader.defaultServices,
    client: any LegacySecureStoreKeychainClient = SecurityFrameworkKeychainClient()
  ) {
    self.legacyServiceBase = Self.defaultLegacyServiceBase
    self.nativeService = Self.defaultNativeService
    self.accessGroup = accessGroup
    self.services = services
    self.backend = SecurityFrameworkKeychainBackend()
    self.lowLevelClient = client
    self.protectedDataGate = nil
  }

  /// Exact ordered list of `kSecAttrService` candidates matching published `expo-secure-store@58.0.2`.
  public func candidateServices(authMode: ExpoSecureStoreAuthMode = .noAuth) -> [String] {
    [
      "\(legacyServiceBase)\(authMode.serviceSuffix)",
      legacyServiceBase,
    ]
  }

  /// Expected Keychain accessibility for `key` during cutover (`GoatPlatformCore` API).
  public static func expectedAccessibility(for key: String) -> LegacySecureStoreAccessibility {
    LegacyExpoSecureStoreKeys.isDeviceOnlyKey(key) ? .whenUnlockedThisDeviceOnly : .whenUnlocked
  }

  /// Legacy accessibility expected for `key` when written by `apps/mobile`.
  public static func legacyAccessibility(for key: String) -> KeychainAccessibility {
    LegacyExpoSecureStoreKeys.isDeviceOnlyKey(key)
      ? .whenUnlockedThisDeviceOnly
      : .whenUnlocked
  }

  /// Native accessibility used when migrating `key` into native Keychain storage.
  public static func migratedAccessibility(for key: String) -> KeychainAccessibility {
    LegacyExpoSecureStoreKeys.isDeviceOnlyKey(key)
      ? .whenUnlockedThisDeviceOnly
      : .afterFirstUnlock
  }

  // MARK: - Synchronous Legacy Client Reads & Deletes (GoatPlatformCore / RN)

  public func readString(forKey key: String) throws -> String? {
    guard let data = try readData(forKey: key) else { return nil }
    guard let text = String(data: data, encoding: .utf8) else {
      throw LegacySecureStoreError.invalidUTF8(key: key)
    }
    return text
  }

  public func readData(forKey key: String) throws -> Data? {
    guard !key.isEmpty else { return nil }
    if let lowLevelClient {
      let keyData = Data(key.utf8)
      for service in services {
        var query = lowLevelBaseQuery(service: service, keyData: keyData)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let (status, result) = lowLevelClient.copyMatching(query)
        switch status {
        case errSecSuccess:
          return result as? Data
        case errSecItemNotFound:
          continue
        case errSecInteractionNotAllowed:
          throw LegacySecureStoreError.protectedDataUnavailable
        default:
          throw LegacySecureStoreError.keychainStatus(status)
        }
      }
      return nil
    }

    if let protectedDataGate, !protectedDataGate.isAvailableNow {
      throw LegacySecureStoreError.protectedDataUnavailable
    }
    return try readRawWithMatchedService(forKey: key, authMode: .noAuth)?.data
  }

  /// Deletes every legacy slot for `key` across `services` so revoked credentials never linger.
  @discardableResult
  public func delete(forKey key: String) throws -> Bool {
    guard !key.isEmpty else { return false }
    var deletedAny = false

    if let lowLevelClient {
      let keyData = Data(key.utf8)
      for service in services {
        let query = lowLevelBaseQuery(service: service, keyData: keyData)
        let status = lowLevelClient.delete(query)
        switch status {
        case errSecSuccess:
          deletedAny = true
        case errSecItemNotFound:
          continue
        case errSecInteractionNotAllowed:
          throw LegacySecureStoreError.protectedDataUnavailable
        default:
          throw LegacySecureStoreError.keychainStatus(status)
        }
      }
      return deletedAny
    }

    for service in services {
      let query = LegacyKeychainLookupQuery(service: service, logicalKey: key, accessGroup: accessGroup)
      let status = backend.delete(query)
      switch status {
      case errSecSuccess:
        deletedAny = true
      case errSecItemNotFound:
        continue
      case errSecInteractionNotAllowed:
        throw LegacySecureStoreError.protectedDataUnavailable
      default:
        throw LegacySecureStoreError.keychainStatus(status)
      }
    }
    return deletedAny
  }

  // MARK: - Protected-Data Gated Reads & Migration (apps/mobile-ios)

  public func readString(
    forKey key: String,
    namespace: LegacySecureStoreNamespace = .nativeSecretStore,
    authMode: ExpoSecureStoreAuthMode = .noAuth
  ) async throws -> String? {
    if let protectedDataGate {
      try await protectedDataGate.waitUntilAvailable()
    }
    return try readStringIfProtectedDataAvailable(forKey: key, namespace: namespace, authMode: authMode)
  }

  public func readStringIfProtectedDataAvailable(
    forKey key: String,
    namespace: LegacySecureStoreNamespace = .nativeSecretStore,
    authMode: ExpoSecureStoreAuthMode = .noAuth
  ) throws -> String? {
    if let protectedDataGate, !protectedDataGate.isAvailableNow {
      throw LegacySecureStoreError.protectedDataUnavailable
    }
    guard let resolved = try resolveEntry(forKey: key, namespace: namespace, authMode: authMode) else {
      return nil
    }
    guard let string = String(data: resolved.data, encoding: .utf8) else {
      throw LegacySecureStoreError.invalidUTF8(key: resolved.matchedKey)
    }
    return string
  }

  public func readJSON<T: Decodable>(
    _ type: T.Type,
    forKey key: String,
    namespace: LegacySecureStoreNamespace = .migratingStorage,
    authMode: ExpoSecureStoreAuthMode = .noAuth,
    decoder: JSONDecoder = JSONDecoder()
  ) async throws -> T? {
    if let protectedDataGate {
      try await protectedDataGate.waitUntilAvailable()
    }
    guard let resolved = try resolveEntry(forKey: key, namespace: namespace, authMode: authMode) else {
      return nil
    }
    do {
      return try decoder.decode(type, from: resolved.data)
    } catch {
      throw LegacySecureStoreError.decodingFailed(key: resolved.matchedKey, description: String(describing: error))
    }
  }

  public func readPenMachineIDs() async throws -> [String]? {
    try await readJSON([String].self, forKey: LegacyExpoSecureStoreKeys.penMachinesIndex, namespace: .migratingStorage)
  }

  public func readPenPairingIDs() async throws -> [String]? {
    try await readJSON([String].self, forKey: LegacyExpoSecureStoreKeys.penPairingsIndex, namespace: .migratingStorage)
  }

  public func migrateKeyToNativeStorage(
    forKey key: String,
    namespace: LegacySecureStoreNamespace = .nativeSecretStore,
    authMode: ExpoSecureStoreAuthMode = .noAuth,
    overwriteExistingNative: Bool = false
  ) throws -> LegacyMigrationOutcome {
    guard authMode == .noAuth else {
      throw LegacySecureStoreError.authenticatedMigrationUnsupported(key: key)
    }
    if let protectedDataGate, !protectedDataGate.isCurrentlyUnlockedNow {
      return .postponedInteractionNotAllowed
    }

    let nativeLookupQuery = LegacyKeychainLookupQuery(
      service: nativeService,
      logicalKey: key,
      accessGroup: accessGroup
    )
    if !overwriteExistingNative {
      switch backend.copyMatching(nativeLookupQuery) {
      case .found:
        return .alreadyPresentInNative
      case .interactionNotAllowed:
        return .postponedInteractionNotAllowed
      case .notFound:
        break
      case .osError(let status):
        throw LegacySecureStoreError.keychainStatus(status)
      }
    }

    let resolved: (service: String, matchedKey: String, data: Data)?
    do {
      resolved = try resolveEntry(forKey: key, namespace: namespace, authMode: authMode)
    } catch LegacySecureStoreError.interactionNotAllowed {
      return .postponedInteractionNotAllowed
    }

    guard let resolved else {
      return .notPresent
    }

    let targetAccessibility = Self.migratedAccessibility(for: key)
    let writeItem = NativeKeychainWriteItem(
      service: nativeService,
      logicalKey: key,
      valueData: resolved.data,
      accessGroup: accessGroup,
      accessibility: targetAccessibility
    )
    let writeStatus: OSStatus = overwriteExistingNative
      ? backend.upsert(writeItem)
      : backend.addIfAbsent(writeItem)
    if writeStatus == errSecDuplicateItem && !overwriteExistingNative {
      return .alreadyPresentInNative
    }
    if writeStatus == errSecInteractionNotAllowed {
      return .postponedInteractionNotAllowed
    }
    guard writeStatus == errSecSuccess else {
      throw LegacySecureStoreError.keychainStatus(writeStatus)
    }

    switch backend.copyMatching(nativeLookupQuery) {
    case .found(let verifiedData):
      guard verifiedData == resolved.data else {
        throw LegacySecureStoreError.migrationVerificationMismatch(key: key)
      }
      return .migrated(
        matchedService: resolved.service,
        matchedKey: resolved.matchedKey,
        accessibility: targetAccessibility
      )
    case .interactionNotAllowed:
      return .postponedInteractionNotAllowed
    case .notFound:
      throw LegacySecureStoreError.migrationVerificationMismatch(key: key)
    case .osError(let status):
      throw LegacySecureStoreError.keychainStatus(status)
    }
  }

  /// Explicit opt-in Keychain deletion helper for post-cutover cleanup or rollback.
  @discardableResult
  public func deleteItem(forKey key: String, service: String) -> OSStatus {
    let query = LegacyKeychainLookupQuery(
      service: service,
      logicalKey: key,
      accessGroup: accessGroup
    )
    return backend.delete(query)
  }

  private func resolveEntry(
    forKey key: String,
    namespace: LegacySecureStoreNamespace,
    authMode: ExpoSecureStoreAuthMode
  ) throws -> (service: String, matchedKey: String, data: Data)? {
    if let primary = try readRawWithMatchedService(forKey: key, authMode: authMode) {
      if namespace == .migratingStorage,
         LegacyExpoSecureStoreKeys.legacyAliasKey(for: key) != nil,
         primary.data == Data(LegacyExpoSecureStoreKeys.removedStorageTombstone.utf8) {
        return nil
      }
      return (primary.service, key, primary.data)
    }

    if namespace == .migratingStorage,
       let alias = LegacyExpoSecureStoreKeys.legacyAliasKey(for: key),
       let legacy = try readRawWithMatchedService(forKey: alias, authMode: authMode) {
      return (legacy.service, alias, legacy.data)
    }

    return nil
  }

  private func readRawWithMatchedService(
    forKey key: String,
    authMode: ExpoSecureStoreAuthMode
  ) throws -> (service: String, data: Data)? {
    for service in candidateServices(authMode: authMode) {
      let query = LegacyKeychainLookupQuery(
        service: service,
        logicalKey: key,
        accessGroup: accessGroup
      )
      switch backend.copyMatching(query) {
      case .found(let data):
        return (service, data)
      case .notFound:
        continue
      case .interactionNotAllowed:
        throw LegacySecureStoreError.interactionNotAllowed
      case .osError(let status):
        throw LegacySecureStoreError.keychainStatus(status)
      }
    }
    return nil
  }

  private func lowLevelBaseQuery(service: String, keyData: Data) -> [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: keyData,
      kSecAttrGeneric as String: keyData,
    ]
    if let accessGroup, !accessGroup.isEmpty {
      query[kSecAttrAccessGroup as String] = accessGroup
    }
    return query
  }
}
