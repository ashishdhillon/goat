import Foundation

// MARK: - LiveGoatCoreClient Core Workspace, Thread, Inbox & Settings Operations

public extension LiveGoatCoreClient {
    func loadWorkspaceSnapshot() async throws -> WorkspaceSnapshot {
        try? bridge.setActiveSurface(.workspace, nowMs: nowMsProvider())
        let state = lock.withLock {
            (machines: machines, activeID: activeEnvironmentID, threads: threads, inbox: inboxItems)
        }
        let active = state.machines.first(where: { $0.id == state.activeID }) ?? state.machines.first
        return WorkspaceSnapshot(
            accountInitials: "G",
            activeMachine: active,
            machines: state.machines,
            bots: [],
            threads: state.threads,
            inboxItems: state.inbox,
            librarySections: Self.canonicalLibrarySections()
        )
    }

    func selectMachine(id: String) async throws -> WorkspaceSnapshot {
        let found = lock.withLock { () -> Bool in
            guard machines.contains(where: { $0.id == id }) else { return false }
            activeEnvironmentID = id
            return true
        }
        guard found else {
            throw GoatCoreError.environmentOffline(environmentID: id)
        }
        return try await loadWorkspaceSnapshot()
    }

    func reconnectMachine(id: String) async throws -> MachineSummary {
        _ = try await performCanonicalRPC(method: "workspace.reconnect", params: ["environmentId": id], environmentID: id)
        if let machine = lock.withLock({ machines.first(where: { $0.id == id }) }) {
            return machine
        }
        throw GoatCoreError.environmentOffline(environmentID: id)
    }

    func removeMachine(id: String) async throws -> WorkspaceSnapshot {
        lock.withLock {
            attachedSockets.removeValue(forKey: id)
            machines.removeAll { $0.id == id }
            threads.removeAll { $0.machineID == id }
            if activeEnvironmentID == id {
                activeEnvironmentID = machines.first?.id
            }
        }
        return try await loadWorkspaceSnapshot()
    }

    func pairMachine(input: PairingMethodInput) async throws -> MachineSummary {
        if let errorMessage = PairingParser.validate(input, urlScheme: identity.urlScheme) {
            throw GoatCoreError.invalidPairingInput(reason: errorMessage)
        }
        let rawPayload: String
        switch input {
        case .qrPayload(let raw):
            rawPayload = try PairingParser.extractPairingURLFromQRPayload(raw)
        case .pairingURI(let uri):
            rawPayload = uri
        case .manualCode(let code):
            rawPayload = code
        }
        _ = try await performCanonicalRPC(method: "pairing.submit", params: ["payload": rawPayload])
        let parsed = PairingParser.parsePairingURL(rawPayload)
        let hostName = parsed.host.isEmpty ? "Paired Host" : parsed.host
        let summary = MachineSummary(
            id: "env-\(UUID().uuidString.prefix(8))",
            name: hostName,
            transportLabel: "Pen Relay",
            status: .online,
            activeThreadCount: 0,
            hostAddress: parsed.host
        )
        lock.withLock { machines.append(summary) }
        return summary
    }

    func launchBotPrompt(botID: String, prompt: String, modelID: String?) async throws -> ThreadSummary {
        var params: [String: Any] = ["botId": botID, "prompt": prompt]
        if let modelID { params["modelId"] = modelID }
        _ = try await performCanonicalRPC(method: "thread.launch", params: params)
        throw GoatCoreError.rpcFailure(message: "Host did not return a launched thread payload.")
    }

    func searchThreads(query: ThreadSearchQuery) async throws -> ThreadPageResult {
        let filtered = lock.withLock {
            threads.filter { thread in
                if let machineID = query.machineID, !machineID.isEmpty, thread.machineID != machineID {
                    return false
                }
                if !query.includeArchived && thread.isArchived { return false }
                let q = query.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if q.isEmpty { return true }
                return thread.title.lowercased().contains(q) || thread.previewText.lowercased().contains(q)
            }
        }
        return ThreadPageResult(items: filtered, nextCursor: nil, hasMore: false, totalCount: filtered.count)
    }

    func setThreadPinned(threadID: String, isPinned: Bool) async throws -> ThreadSummary {
        _ = try await performCanonicalRPC(method: "thread.pin", params: ["threadId": threadID, "pinned": isPinned])
        guard let existing = lock.withLock({ threads.first(where: { $0.id == threadID }) }) else {
            throw GoatCoreError.rpcFailure(message: "Thread \(threadID) not found.")
        }
        return existing
    }

    func setThreadArchived(threadID: String, isArchived: Bool) async throws -> ThreadSummary {
        _ = try await performCanonicalRPC(method: "thread.archive", params: ["threadId": threadID, "archived": isArchived])
        guard let existing = lock.withLock({ threads.first(where: { $0.id == threadID }) }) else {
            throw GoatCoreError.rpcFailure(message: "Thread \(threadID) not found.")
        }
        return existing
    }

    func resolveDecision(decisionID: String, action: InboxDecisionAction) async throws {
        _ = try await performCanonicalRPC(
            method: "decision.resolve",
            params: ["decisionId": decisionID, "action": action.rawValue]
        )
    }

    func answerDecision(decisionID: String, answer: String) async throws {
        _ = try await performCanonicalRPC(
            method: "decision.answer",
            params: ["decisionId": decisionID, "answer": answer]
        )
    }

    func snoozeInboxItem(itemID: String, durationLabel: String) async throws {
        _ = try await performCanonicalRPC(
            method: "inbox.snooze",
            params: ["itemId": itemID, "duration": durationLabel]
        )
    }

    func unsnoozeInboxItem(itemID: String) async throws {
        _ = try await performCanonicalRPC(method: "inbox.unsnooze", params: ["itemId": itemID])
    }

    func markInboxItemRead(itemID: String) async throws {
        _ = try await performCanonicalRPC(method: "inbox.markRead", params: ["itemId": itemID])
    }

    func markAllInboxRead() async throws {
        _ = try await performCanonicalRPC(method: "inbox.markAllRead")
    }

    func loadThreadDetail(threadID: String, machineID: String?) async throws -> ThreadDetailSnapshot {
        let envID = machineID ?? lock.withLock { activeEnvironmentID } ?? ""
        try? bridge.setActiveSurface(.thread(environmentID: envID, threadID: threadID), nowMs: nowMsProvider())
        _ = try await performCanonicalRPC(
            method: "thread.read",
            params: ["threadId": threadID],
            environmentID: machineID
        )
        throw GoatCoreError.rpcFailure(message: "Thread detail projection not available for \(threadID).")
    }

    func sendMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem],
        configuration: ComposerConfiguration?
    ) async throws -> ThreadMessageItem {
        _ = try await performCanonicalRPC(
            method: "thread.send",
            params: ["threadId": threadID, "text": text, "attachmentCount": attachments.count]
        )
        return ThreadMessageItem(
            id: "msg-\(UUID().uuidString.prefix(8))",
            role: .user,
            authorLabel: "You",
            body: text,
            timestampLabel: "Just now",
            isStreaming: false
        )
    }

    func stopThreadRun(threadID: String) async throws -> ThreadDetailSnapshot {
        _ = try await performCanonicalRPC(method: "thread.interrupt", params: ["threadId": threadID])
        return try await loadThreadDetail(threadID: threadID, machineID: nil)
    }

    func updateComposerConfiguration(
        threadID: String,
        configuration: ComposerConfiguration
    ) async throws -> ComposerConfiguration {
        _ = try await performCanonicalRPC(
            method: "thread.configure",
            params: ["threadId": threadID, "modelId": configuration.modelID]
        )
        return configuration
    }

    func queueOutboxMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem]
    ) async throws -> OutboxMessageEntry {
        _ = try await performCanonicalRPC(
            method: "outbox.enqueue",
            params: ["threadId": threadID, "text": text, "attachmentCount": attachments.count]
        )
        return OutboxMessageEntry(
            id: "outbox-\(UUID().uuidString.prefix(8))",
            threadID: threadID,
            text: text,
            attachments: attachments,
            createdLabel: "Just now",
            status: .queued
        )
    }

    func retryOutboxMessage(entryID: String) async throws -> ThreadMessageItem {
        _ = try await performCanonicalRPC(method: "outbox.retry", params: ["entryId": entryID])
        return ThreadMessageItem(
            id: "msg-retry-\(entryID)",
            role: .user,
            authorLabel: "You",
            body: "",
            timestampLabel: "Just now",
            isStreaming: false
        )
    }

    func cancelOutboxMessage(entryID: String) async throws {
        _ = try await performCanonicalRPC(method: "outbox.cancel", params: ["entryId": entryID])
    }

    func loadLibrarySettings(identity: GoatAppIdentity) async throws -> LibrarySettingsSnapshot {
        let (privacy, appearance, machineCount) = lock.withLock {
            (notificationPrivacy, appearancePreference, machines.count)
        }
        let metrics = bridge.ffiMetrics()
        return LibrarySettingsSnapshot(
            notificationPrivacy: privacy,
            appearance: appearance,
            storage: StorageCacheBreakdown(
                volatileRenderCacheBytes: 0,
                volatileMediaThumbnailBytes: 0,
                volatileOfflineThreadsBytes: 0,
                durableMetadataCount: machineCount,
                pairedMachineCredentialsCount: machineCount
            ),
            diagnostics: DiagnosticsSnapshot(
                appVersion: "2.0.0",
                buildNumber: "M3-INT",
                flavorLabel: identity.displayName,
                penChannelLabel: identity.penChannel.rawValue,
                bundleIdentifier: identity.bundleIdentifier,
                activeRouteSummary: "Megazord FFI · \(metrics.eventsPerFfiCallLabel)",
                sqliteSuspensionSummary: "Dual-SQLite 0xdead10cc wired"
            )
        )
    }

    func updateNotificationPrivacy(_ mode: NotificationPrivacyMode) async throws -> NotificationPrivacyMode {
        lock.withLock { notificationPrivacy = mode }
        return mode
    }

    func updateAppearancePreference(_ preference: AppearancePreference) async throws -> AppearancePreference {
        lock.withLock { appearancePreference = preference }
        return preference
    }

    func clearVolatileCache() async throws -> StorageCacheBreakdown {
        try bridge.trimMemory(keepActiveSurface: true)
        let machineCount = lock.withLock { machines.count }
        return StorageCacheBreakdown(
            volatileRenderCacheBytes: 0,
            volatileMediaThumbnailBytes: 0,
            volatileOfflineThreadsBytes: 0,
            durableMetadataCount: machineCount,
            pairedMachineCredentialsCount: machineCount,
            lastClearedLabel: "Just now"
        )
    }

    static func canonicalLibrarySections() -> [LibrarySectionSummary] {
        [
            LibrarySectionSummary(id: "pull-requests", title: "Pull Requests", subtitle: "Checks, reviews & merge gates", sfSymbol: "arrow.triangle.pull", itemCount: 0),
            LibrarySectionSummary(id: "diff-viewer", title: "Diff Viewer", subtitle: "Working tree & branch diffs", sfSymbol: "doc.text.magnifyingglass", itemCount: 0),
            LibrarySectionSummary(id: "files-browser", title: "Files Browser", subtitle: "Workspace tree & search", sfSymbol: "folder", itemCount: 0),
            LibrarySectionSummary(id: "terminal", title: "Terminal", subtitle: "Multi-session PTY shell", sfSymbol: "terminal", itemCount: 0),
        ]
    }
}
