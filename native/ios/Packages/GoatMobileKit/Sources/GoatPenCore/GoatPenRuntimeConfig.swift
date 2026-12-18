import Foundation

/// Resolves the Pen relay channel (`dev` vs `release`) without relying on the legacy
/// `si.goat.goat2.mobile.dev` prefix check (M0-A RFC Section 1.1 `PenChannel` contract).
///
/// Precedence:
/// 1. Explicit build/environment override (`explicitChannel`, Info.plist `GOATPenChannel`, or legacy `GOAT_PEN_CHANNEL`).
/// 2. Bundle identifier ending in `.dev` or containing `.dev.` (e.g. `si.goat.goat2.native.dev`,
///    `si.goat.goat2.mobile.dev`, `si.goat.goat2.mobile.dev.widgets`).
/// 3. Defaults to `.release` (so `si.goat.goat2.native` preview uses production relays).
public enum GoatPenChannelSelection: String, Sendable, Equatable {
  /// Standardized Info.plist key across `GoatPenRuntimeConfig`, `Info.plist`, and `GoatAppIdentity`.
  public static let infoPlistKey = "GOATPenChannel"
  /// Legacy Info.plist key retained as fallback for older RN builds.
  public static let legacyInfoPlistKey = "GOAT_PEN_CHANNEL"

  case dev
  case release

  public static func resolve(
    bundleIdentifier: String?,
    explicitChannel: String? = nil
  ) -> GoatPenChannelSelection {
    if let raw = explicitChannel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
       !raw.isEmpty,
       !raw.hasPrefix("$(") {
      if raw == "dev" || raw == "development" { return .dev }
      if raw == "release" || raw == "prod" || raw == "production" { return .release }
    }
    guard let id = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
      return .release
    }
    if id.hasSuffix(".dev") || id.contains(".dev.") {
      return .dev
    }
    return .release
  }

  public static func resolveFromMainBundle(bundle: Bundle = .main) -> GoatPenChannelSelection {
    let explicit = (bundle.object(forInfoDictionaryKey: infoPlistKey) as? String)
      ?? (bundle.object(forInfoDictionaryKey: legacyInfoPlistKey) as? String)
    return resolve(bundleIdentifier: bundle.bundleIdentifier, explicitChannel: explicit)
  }
}

/// Canonical on-disk storage layout and file protection policy for the dual Rust SQLite stores
/// (`conversations.sqlite` + sibling `shell-store.sqlite` and their `-wal`/`-shm` sidecars),
/// ensuring zero-data-loss cutover and `0xdead10cc` / backup-exclusion hygiene across RN and native iOS.
public enum GoatConversationCacheStorage {
  public static let directoryName = "goat-conversation-cache"
  public static let fileName = "conversations.sqlite"
  public static let shellStoreFileName = "shell-store.sqlite"
  /// Never `.complete`: SQLite maps `-shm`, which SIGBUSes once the device locks under `.complete`.
  #if os(iOS) || os(tvOS) || os(watchOS) || targetEnvironment(macCatalyst)
  public static let protection = FileProtectionType.completeUntilFirstUserAuthentication
  #endif

  public static func defaultDirectory(fileManager: FileManager = .default) throws -> URL {
    try fileManager
      .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent(directoryName, isDirectory: true)
  }

  public static func databaseFiles(in directory: URL) -> [URL] {
    ["", "-wal", "-shm"].map { directory.appendingPathComponent(fileName + $0) }
  }

  public static func shellStoreFiles(in directory: URL) -> [URL] {
    ["", "-wal", "-shm"].map { directory.appendingPathComponent(shellStoreFileName + $0) }
  }

  /// All dual-SQLite files (`conversations.sqlite{,-wal,-shm}` + `shell-store.sqlite{,-wal,-shm}`).
  public static func allDatabaseFiles(in directory: URL) -> [URL] {
    databaseFiles(in: directory) + shellStoreFiles(in: directory)
  }

  /// Creates the cache directory, excludes the directory and every existing dual-SQLite file from
  /// iCloud/iTunes backup (per-item flag, not inherited), and applies
  /// `completeUntilFirstUserAuthentication` on iOS/Mac Catalyst.
  public static func prepare(directory: URL, fileManager: FileManager = .default) throws {
    #if os(iOS) || os(tvOS) || os(watchOS) || targetEnvironment(macCatalyst)
    let attributes: [FileAttributeKey: Any] = [.protectionKey: protection]
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
    try fileManager.setAttributes(attributes, ofItemAtPath: directory.path)
    #else
    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    #endif

    try protectDatabaseFiles(in: directory, fileManager: fileManager)

    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var mutableDirectory = directory
    try mutableDirectory.setResourceValues(values)
  }

  /// Applies `completeUntilFirstUserAuthentication` (on iOS/Catalyst) and `isExcludedFromBackup = true`
  /// to BOTH `conversations.sqlite{,-wal,-shm}` AND sibling `shell-store.sqlite{,-wal,-shm}` where they exist.
  public static func protectDatabaseFiles(in directory: URL, fileManager: FileManager = .default) throws {
    for url in allDatabaseFiles(in: directory) where fileManager.fileExists(atPath: url.path) {
      #if os(iOS) || os(tvOS) || os(watchOS) || targetEnvironment(macCatalyst)
      try fileManager.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
      #endif
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutableFile = url
      try mutableFile.setResourceValues(values)
    }
  }
}
