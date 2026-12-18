import Foundation

/// Builds the dependency-ordered Keychain cutover plan for `LegacyExpoSecureStoreMigrator`,
/// covering Pen keys/records, Cloud v2 chunked metadata, sharded credentials/DPoP tokens,
/// offline approval outbox DEKs (`goat.offline-outbox.dek.*`), and legacy `goat.connections` v0 fallback.
struct LegacyExpoSecureStorePlanBuilder: Sendable {
    typealias MigrationKeySpec = LegacyExpoSecureStoreMigrator.MigrationKeySpec

    enum PlanBuildResult {
        case success([MigrationKeySpec])
        case postponed(String)
        case failure(String)
    }

    let reader: LegacyExpoSecureStoreReader
    let staticInventory: [MigrationKeySpec]
    let localCatalogMetadataProvider: any LocalCatalogMetadataProvider
    let shardedSecretKeysProvider: (@Sendable () -> [String])?

    func buildDependencyOrderedPlan() -> PlanBuildResult {
        var leafKeySpecs: [MigrationKeySpec] = []
        var parentRecordSpecs: [MigrationKeySpec] = []
        var indexSpecs: [MigrationKeySpec] = []
        var seenKeys: Set<String> = []

        func appendUnique(_ spec: MigrationKeySpec, into array: inout [MigrationKeySpec]) {
            guard seenKeys.insert(spec.key).inserted else { return }
            array.append(spec)
        }

        // 1. Pen machines & pairings (Noise leaf keys -> records -> indexes last).
        switch inspectPenIndex(
            indexKey: LegacyExpoSecureStoreKeys.penMachinesIndex,
            recordKeyBuilder: LegacyExpoSecureStoreKeys.penMachineKey(nodeID:),
            label: "Pen machine",
            extractKeyRefs: extractMachineNoiseKeyRefs(from:)
        ) {
        case .postponed(let key): return .postponed(key)
        case .failure(let message): return .failure(message)
        case .found(let refs, let records):
            for keyRef in refs {
                appendUnique(MigrationKeySpec(key: keyRef, namespace: .nativeSecretStore, required: true), into: &leafKeySpecs)
            }
            for recKey in records {
                appendUnique(MigrationKeySpec(key: recKey, namespace: .migratingStorage, required: true), into: &parentRecordSpecs)
            }
            appendUnique(MigrationKeySpec(key: LegacyExpoSecureStoreKeys.penMachinesIndex, namespace: .migratingStorage, required: true), into: &indexSpecs)
        case .absent: break
        }

        switch inspectPenIndex(
            indexKey: LegacyExpoSecureStoreKeys.penPairingsIndex,
            recordKeyBuilder: LegacyExpoSecureStoreKeys.penPairingKey(nodeID:),
            label: "Pen pairing",
            extractKeyRefs: extractPairingNoiseKeyRefs(from:)
        ) {
        case .postponed(let key): return .postponed(key)
        case .failure(let message): return .failure(message)
        case .found(let refs, let records):
            for keyRef in refs {
                appendUnique(MigrationKeySpec(key: keyRef, namespace: .nativeSecretStore, required: true), into: &leafKeySpecs)
            }
            for recKey in records {
                appendUnique(MigrationKeySpec(key: recKey, namespace: .migratingStorage, required: true), into: &parentRecordSpecs)
            }
            appendUnique(MigrationKeySpec(key: LegacyExpoSecureStoreKeys.penPairingsIndex, namespace: .migratingStorage, required: true), into: &indexSpecs)
        case .absent: break
        }

        // 2. Cloud v2 chunked account metadata (parts first -> header last).
        switch inspectCloudAccountMeta() {
        case .postponed(let key): return .postponed(key)
        case .failure(let message): return .failure(message)
        case .found(let partKeys):
            for partKey in partKeys {
                appendUnique(MigrationKeySpec(key: partKey, namespace: .nativeSecretStore, required: true), into: &leafKeySpecs)
            }
            appendUnique(MigrationKeySpec(key: LegacyExpoSecureStoreKeys.cloudMetaV1, namespace: .nativeSecretStore, required: true), into: &indexSpecs)
        case .absent: break
        }

        // 3. Authoritative sharded secrets + offline outbox DEKs + legacy v1/v0 connection fallback.
        switch discoverShardedSecretKeys() {
        case .postponed(let key): return .postponed(key)
        case .failure(let message): return .failure(message)
        case .authoritativeEnvelope(let requiredKeys, let optionalOutboxDekKeys):
            for secretKey in requiredKeys {
                appendUnique(MigrationKeySpec(key: secretKey, namespace: .nativeSecretStore, required: true), into: &leafKeySpecs)
            }
            for dekKey in optionalOutboxDekKeys {
                appendUnique(MigrationKeySpec(key: dekKey, namespace: .nativeSecretStore, required: false), into: &leafKeySpecs)
            }
        case .legacyFallback(let requiredKeys, let optionalOutboxDekKeys, let includeMonolith, let includeLegacyV0):
            for secretKey in requiredKeys {
                appendUnique(MigrationKeySpec(key: secretKey, namespace: .nativeSecretStore, required: true), into: &leafKeySpecs)
            }
            for dekKey in optionalOutboxDekKeys {
                appendUnique(MigrationKeySpec(key: dekKey, namespace: .nativeSecretStore, required: false), into: &leafKeySpecs)
            }
            if includeMonolith {
                appendUnique(MigrationKeySpec(key: LegacyExpoSecureStoreKeys.legacyConnectionCatalogV1, namespace: .migratingStorage, required: false), into: &parentRecordSpecs)
            }
            if includeLegacyV0 {
                appendUnique(MigrationKeySpec(key: LegacyExpoSecureStoreKeys.legacyConnectionsV0, namespace: .migratingStorage, required: false), into: &parentRecordSpecs)
            }
        }

        var staticSpecs: [MigrationKeySpec] = []
        for spec in staticInventory {
            appendUnique(spec, into: &staticSpecs)
        }

        return .success(leafKeySpecs + parentRecordSpecs + staticSpecs + indexSpecs)
    }

    private enum CloudMetaInspectionResult {
        case absent
        case found(partKeys: [String])
        case postponed(String)
        case failure(String)
    }

    private func inspectCloudAccountMeta() -> CloudMetaInspectionResult {
        let raw: String?
        do {
            raw = try reader.readStringIfProtectedDataAvailable(
                forKey: LegacyExpoSecureStoreKeys.cloudMetaV1,
                namespace: .nativeSecretStore
            )
        } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
            return .postponed(LegacyExpoSecureStoreKeys.cloudMetaV1)
        } catch {
            return .failure("Could not inspect cloud account metadata: \(error.localizedDescription)")
        }

        guard let raw else { return .absent }
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure("Cloud account metadata is damaged.")
        }

        if let version = obj["v"] as? Int, version == 2 {
            guard let slot = obj["slot"] as? Int, (slot == 0 || slot == 1),
                  let parts = obj["parts"] as? Int, (1...32).contains(parts) else {
                return .failure("Cloud v2 account metadata header is damaged.")
            }
            var partKeys: [String] = []
            for index in 0..<parts {
                let partKey = LegacyExpoSecureStoreKeys.cloudMetaPartKey(slot: slot, index: index)
                do {
                    guard try reader.readStringIfProtectedDataAvailable(forKey: partKey, namespace: .nativeSecretStore) != nil else {
                        return .failure("Missing cloud account metadata part \(partKey).")
                    }
                } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
                    return .postponed(partKey)
                } catch {
                    return .failure("Could not inspect cloud metadata part \(partKey): \(error.localizedDescription)")
                }
                partKeys.append(partKey)
            }
            return .found(partKeys: partKeys)
        }

        return .found(partKeys: [])
    }

    private enum IndexInspectionResult {
        case absent
        case found(keyRefs: [String], recordKeys: [String])
        case postponed(String)
        case failure(String)
    }

    private func inspectPenIndex(
        indexKey: String,
        recordKeyBuilder: (String) -> String,
        label: String,
        extractKeyRefs: (Data) throws -> [String]
    ) -> IndexInspectionResult {
        let rawIndex: String?
        do {
            rawIndex = try reader.readStringIfProtectedDataAvailable(forKey: indexKey, namespace: .migratingStorage)
        } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
            return .postponed(indexKey)
        } catch {
            return .failure("Could not read \(label) index: \(error.localizedDescription)")
        }

        guard let rawIndex else { return .absent }
        guard let indexData = rawIndex.data(using: .utf8),
              let nodeIDs = try? JSONDecoder().decode([String].self, from: indexData) else {
            return .failure("\(label) index is damaged.")
        }

        var keyRefs: [String] = []
        var recordKeys: [String] = []
        for nodeID in nodeIDs {
            guard LegacyExpoSecureStoreKeys.isValidPenNodeID(nodeID) else {
                return .failure("\(label) index contains invalid Pen node id '\(nodeID)'.")
            }
            let recordKey = recordKeyBuilder(nodeID)
            let rawRecord: String?
            do {
                rawRecord = try reader.readStringIfProtectedDataAvailable(forKey: recordKey, namespace: .migratingStorage)
            } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
                return .postponed(recordKey)
            } catch {
                return .failure("Could not read \(label) record \(recordKey): \(error.localizedDescription)")
            }
            guard let rawRecord, let recordData = rawRecord.data(using: .utf8) else {
                return .failure("Missing \(label) record for indexed node \(nodeID).")
            }
            do {
                keyRefs.append(contentsOf: try extractKeyRefs(recordData))
            } catch {
                return .failure("\(label) record \(recordKey) is damaged: \(error.localizedDescription)")
            }
            recordKeys.append(recordKey)
        }
        return .found(keyRefs: keyRefs, recordKeys: recordKeys)
    }

    private static func isValidPhoneKeyRef(_ ref: String) -> Bool {
        if ref == LegacyExpoSecureStoreKeys.cloudNoiseKeyV1 { return true }
        return ref.hasPrefix(LegacyExpoSecureStoreKeys.penKeyPrefix) && ref.count > LegacyExpoSecureStoreKeys.penKeyPrefix.count
    }

    private func extractMachineNoiseKeyRefs(from data: Data) throws -> [String] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LegacySecureStoreError.decodingFailed(key: "pen.machine", description: "Expected JSON object")
        }
        guard let phoneKeyRef = obj["phoneKeyRef"] as? String, Self.isValidPhoneKeyRef(phoneKeyRef) else {
            throw LegacySecureStoreError.decodingFailed(key: "phoneKeyRef", description: "Missing or invalid phoneKeyRef")
        }
        var refs = [phoneKeyRef]
        if let prevRef = obj["previousPhoneKeyRef"] as? String, !prevRef.isEmpty {
            guard Self.isValidPhoneKeyRef(prevRef) else {
                throw LegacySecureStoreError.decodingFailed(key: "previousPhoneKeyRef", description: "Invalid previousPhoneKeyRef")
            }
            refs.append(prevRef)
        }
        return refs
    }

    private func extractPairingNoiseKeyRefs(from data: Data) throws -> [String] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LegacySecureStoreError.decodingFailed(key: "pen.pairing", description: "Expected JSON object")
        }
        var refs: [String] = []
        for slotName in ["pending", "current", "previous"] {
            guard let slot = obj[slotName] as? [String: Any],
                  let keyObj = slot["key"] as? [String: Any] else { continue }
            guard let publicKey = keyObj["publicKey"] as? String,
                  !publicKey.isEmpty,
                  let privateKeyRef = keyObj["privateKeyRef"] as? String,
                  privateKeyRef == LegacyExpoSecureStoreKeys.penNoisePrivateKey(publicKey: publicKey),
                  keyObj["privateKey"] == nil else {
                throw LegacySecureStoreError.decodingFailed(key: slotName, description: "Damaged pairing key slot")
            }
            refs.append(privateKeyRef)
        }
        guard !refs.isEmpty else {
            throw LegacySecureStoreError.decodingFailed(key: "pen.pairing", description: "No valid key slots")
        }
        return refs
    }

    private enum ShardedDiscoveryResult {
        case authoritativeEnvelope(requiredKeys: [String], optionalOutboxDekKeys: [String])
        case legacyFallback(
            requiredKeys: [String],
            optionalOutboxDekKeys: [String],
            includeMonolith: Bool,
            includeLegacyV0: Bool
        )
        case postponed(String)
        case failure(String)
    }

    private func discoverShardedSecretKeys() -> ShardedDiscoveryResult {
        var extraKeys = shardedSecretKeysProvider?() ?? []

        // 1. Authoritative local catalog metadata envelope in `goat-hot-shell.db`.
        do {
            if let envelopeRaw = try localCatalogMetadataProvider.readCatalogMetadataEnvelopeJSON() {
                switch CatalogSchemaValidator.validateV2Envelope(json: envelopeRaw) {
                case .success(let validated):
                    for connID in validated.credentialIDs where !connID.isEmpty {
                        extraKeys.append(LegacyExpoSecureStoreKeys.shardedCredentialKey(connectionID: connID))
                    }
                    for envID in validated.remoteDpopEnvironmentIDs where !envID.isEmpty {
                        extraKeys.append(LegacyExpoSecureStoreKeys.shardedDpopKey(environmentID: envID))
                    }
                    let dekKeys = outboxDekKeys(for: validated.environmentIDs)
                    return .authoritativeEnvelope(requiredKeys: extraKeys, optionalOutboxDekKeys: dekKeys)
                case .failure(let error):
                    return .failure("Local connection catalog metadata invalid: \(error)")
                }
            }
        } catch {
            return .failure("Could not read local catalog metadata envelope: \(error.localizedDescription)")
        }

        // 2. Legacy v1 monolith (`goat.connection-catalog.v1`).
        let catalogRaw: String?
        do {
            catalogRaw = try reader.readStringIfProtectedDataAvailable(
                forKey: LegacyExpoSecureStoreKeys.legacyConnectionCatalogV1,
                namespace: .migratingStorage
            )
        } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
            return .postponed(LegacyExpoSecureStoreKeys.legacyConnectionCatalogV1)
        } catch {
            return .failure("Could not inspect legacy connection catalog: \(error.localizedDescription)")
        }

        if let catalogRaw {
            switch CatalogSchemaValidator.validateV1CatalogDocument(json: catalogRaw) {
            case .success:
                let dekKeys = outboxDekKeys(for: CatalogSchemaValidator.extractEnvironmentIDsFromV1Catalog(json: catalogRaw))
                return .legacyFallback(
                    requiredKeys: extraKeys,
                    optionalOutboxDekKeys: dekKeys,
                    includeMonolith: true,
                    includeLegacyV0: false
                )
            case .failure(let error):
                return .failure("Legacy connection catalog invalid: \(error)")
            }
        }

        // 3. Pre-catalog legacy `goat.connections` v0 fallback.
        let legacyV0Raw: String?
        do {
            legacyV0Raw = try reader.readStringIfProtectedDataAvailable(
                forKey: LegacyExpoSecureStoreKeys.legacyConnectionsV0,
                namespace: .migratingStorage
            )
        } catch LegacySecureStoreError.interactionNotAllowed, LegacySecureStoreError.protectedDataUnavailable {
            return .postponed(LegacyExpoSecureStoreKeys.legacyConnectionsV0)
        } catch {
            return .failure("Could not inspect legacy connections v0: \(error.localizedDescription)")
        }

        if let legacyV0Raw {
            let dekKeys = outboxDekKeys(for: extractLegacyV0EnvironmentIDs(json: legacyV0Raw))
            return .legacyFallback(
                requiredKeys: extraKeys,
                optionalOutboxDekKeys: dekKeys,
                includeMonolith: false,
                includeLegacyV0: true
            )
        }

        return .legacyFallback(
            requiredKeys: extraKeys,
            optionalOutboxDekKeys: [],
            includeMonolith: false,
            includeLegacyV0: false
        )
    }

    private func outboxDekKeys(for environmentIDs: [String]) -> [String] {
        environmentIDs
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map {
                LegacyExpoSecureStoreKeys.offlineOutboxDekKey(
                    encodedEnvironmentID: LegacyExpoSecureStoreKeys.encodeSecureKeySegment($0)
                )
            }
    }

    private func extractLegacyV0EnvironmentIDs(json raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }
        let entries: [[String: Any]]
        if let arr = parsed as? [[String: Any]] {
            entries = arr
        } else if let obj = parsed as? [String: Any], let arr = obj["connections"] as? [[String: Any]] {
            entries = arr
        } else {
            return []
        }
        var ids = Set<String>()
        for entry in entries {
            for field in ["environmentId", "id"] {
                if let val = entry[field] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ids.insert(val)
                    break
                }
            }
        }
        return ids.sorted()
    }
}
