import Foundation
import SwiftUI

#if canImport(UIKit)
import GoatThreadFeedCore
import UIKit

/// Pure-Swift local reducer backend used ONLY when `GoatClientCore` Rust `FeedReducerHandle`
/// has not been registered on `FeedReducerRegistry.shared` (e.g., Debug previews without FFI binary).
/// When `GoatClientCore` IS linked, `GoatFeedReducerBridge.make` takes precedence automatically.
final class LocalThreadFeedReducerBackend: FeedReducerBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0

    func applyBatchStructured(_ batch: [String: Any]) throws -> FeedBackendOutcome {
        guard let ops = batch["ops"] as? [[String: Any]],
              let first = ops.first,
              let opType = first["op"] as? String,
              opType == "reset",
              let rawRows = first["rows"] as? [[String: Any]] else {
            return .rejected(revision: lock.withLock { revision }, reason: .invalid, opIndex: 0)
        }
        let rows: [FeedRow] = rawRows.compactMap { dict in
            guard let id = dict["id"] as? String,
                  let kindRaw = dict["kind"] as? String,
                  let kind = FeedKind(rawValue: kindRaw) else {
                return nil
            }
            let textLane: TextLane? = (dict["text"] as? String).map { TextLane(base: 0, value: $0) }
            let outputLane: TextLane? = (dict["output"] as? String).map { TextLane(base: 0, value: $0) }
            var fields: [String: JSONValue] = [:]
            if let rawFields = dict["fields"] as? [String: Any] {
                for (k, v) in rawFields {
                    if let parsed = JSONValue.from(v) {
                        fields[k] = parsed
                    }
                }
            }
            return FeedRow(id: id, kind: kind, text: textLane, output: outputLane, fields: fields)
        }
        let (fromRev, nextRev) = lock.withLock { () -> (Int, Int) in
            let prev = revision
            revision += 1
            return (prev, revision)
        }
        let diff = FeedDiff(reset: true)
        let commands = FeedViewCommands(reset: true, structural: true, changesContentSize: true)
        let delta = FeedAppliedDelta(
            fromRevision: fromRev,
            revision: nextRev,
            diff: diff,
            commands: commands,
            resetRows: rows,
            orderedIds: rows.map(\.id)
        )
        return .applied(delta)
    }

    func applyBatchJson(_ rawJson: String) throws -> FeedBackendOutcome {
        guard let data = rawJson.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .rejected(revision: lock.withLock { revision }, reason: .invalid, opIndex: 0)
        }
        return try applyBatchStructured(dict)
    }

    func reset() throws {
        lock.withLock { revision = 0 }
    }
}

/// Bridges `GoatMobileKit`'s native `UICollectionView` feed (`GoatThreadFeedCoreView`) into SwiftUI
/// `ThreadDetailView`, eliminating `ScrollView + LazyVStack` overhead on iOS while keeping
/// `PinnedTailAnchor`, `UICollectionViewDiffableDataSource`, and `GoatColorPalette` themes synced.
public struct NativeThreadFeedCollectionView: UIViewRepresentable {
    public let messages: [ThreadMessageItem]
    public let streamingTail: String
    public let palette: GoatColorPalette
    public let isDark: Bool
    public let scrollToBottomNonce: Int
    public let onPinnedStateChanged: (Bool) -> Void
    public let onResolveApproval: (String, InboxDecisionAction) -> Void

    public init(
        messages: [ThreadMessageItem],
        streamingTail: String,
        palette: GoatColorPalette,
        isDark: Bool,
        scrollToBottomNonce: Int,
        onPinnedStateChanged: @escaping (Bool) -> Void,
        onResolveApproval: @escaping (String, InboxDecisionAction) -> Void
    ) {
        self.messages = messages
        self.streamingTail = streamingTail
        self.palette = palette
        self.isDark = isDark
        self.scrollToBottomNonce = scrollToBottomNonce
        self.onPinnedStateChanged = onPinnedStateChanged
        self.onResolveApproval = onResolveApproval
    }

    @MainActor
    public final class Coordinator {
        var lastSignature: String = ""
        var lastScrollNonce: Int = 0
        var onPinnedStateChanged: (Bool) -> Void
        var onResolveApproval: (String, InboxDecisionAction) -> Void

        init(
            onPinnedStateChanged: @escaping (Bool) -> Void,
            onResolveApproval: @escaping (String, InboxDecisionAction) -> Void
        ) {
            self.onPinnedStateChanged = onPinnedStateChanged
            self.onResolveApproval = onResolveApproval
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            onPinnedStateChanged: onPinnedStateChanged,
            onResolveApproval: onResolveApproval
        )
    }

    public func makeUIView(context: Context) -> GoatThreadFeedCoreView {
        if !FeedReducerRegistry.shared.isAvailable {
            FeedReducerRegistry.shared.register { LocalThreadFeedReducerBackend() }
        }
        let view = GoatThreadFeedCoreView(frame: .zero)
        view.setKeyboardDismissMode("interactive")
        view.setThemeJson(Self.encodeFeedThemeJSON(palette: palette, isDark: isDark))
        view.onScrollPositionChange = { [weak coordinator = context.coordinator] event in
            guard let pinned = event["pinned"] as? Bool else { return }
            Task { @MainActor [weak coordinator] in
                coordinator?.onPinnedStateChanged(pinned)
            }
        }
        view.onApprovalDecision = { [weak coordinator = context.coordinator] event in
            guard let decisionID = (event["requestId"] as? String)
                ?? (event["decisionId"] as? String)
                ?? (event["rowId"] as? String),
                  let decision = event["decision"] as? String else {
                return
            }
            let action: InboxDecisionAction = (decision == "accept" || decision == "acceptForSession") ? .approve : .deny
            Task { @MainActor [weak coordinator] in
                coordinator?.onResolveApproval(decisionID, action)
            }
        }
        return view
    }

    public func updateUIView(_ uiView: GoatThreadFeedCoreView, context: Context) {
        context.coordinator.onPinnedStateChanged = onPinnedStateChanged
        context.coordinator.onResolveApproval = onResolveApproval

        uiView.setThemeJson(Self.encodeFeedThemeJSON(palette: palette, isDark: isDark))

        let signature = "\(messages.count):\(messages.last?.id ?? ""):\(messages.last?.body.count ?? 0):\(streamingTail.count):\(isDark)"
        if signature != context.coordinator.lastSignature {
            context.coordinator.lastSignature = signature
            let batch = Self.buildResetBatch(messages: messages, streamingTail: streamingTail)
            uiView.applyRowBatch(batch, resolve: { _ in }, reject: { _, _ in })
        }

        if scrollToBottomNonce != context.coordinator.lastScrollNonce {
            context.coordinator.lastScrollNonce = scrollToBottomNonce
            uiView.scrollToBottom(animated: true)
        }
    }

    static func buildResetBatch(messages: [ThreadMessageItem], streamingTail: String) -> [String: Any] {
        var rows: [[String: Any]] = []
        for message in messages {
            let fullText = message.isStreaming && !streamingTail.isEmpty
                ? message.body + streamingTail
                : message.body
            let kind: String = message.role == .user ? "user" : (message.role == .system ? "status" : "assistant")
            rows.append([
                "id": message.id,
                "kind": kind,
                "text": fullText,
                "fields": [
                    "author": message.authorLabel,
                    "timestamp": message.timestampLabel,
                    "streaming": message.isStreaming,
                ],
            ])
            for tool in message.toolCalls {
                rows.append([
                    "id": "\(message.id)-tool-\(tool.id)",
                    "kind": "tool",
                    "output": tool.outputPreview,
                    "fields": [
                        "title": tool.toolName,
                        "status": tool.status.rawValue,
                        "duration": tool.durationLabel,
                        "summary": tool.argumentsPreview,
                    ],
                ])
            }
            if let approval = message.inlineApproval {
                rows.append([
                    "id": "\(message.id)-approval-\(approval.decisionID)",
                    "kind": "approval",
                    "fields": [
                        "requestId": approval.decisionID,
                        "decisionId": approval.decisionID,
                        "title": approval.title,
                        "summary": approval.summary,
                        "requiresBiometric": approval.requiresBiometricApproval,
                    ],
                ])
            }
        }
        return [
            "ops": [
                [
                    "op": "reset",
                    "rows": rows,
                ],
            ],
        ]
    }

    static func encodeFeedThemeJSON(palette: GoatColorPalette, isDark: Bool) -> String {
        let colors: [String: String] = [
            "canvas": palette.screen.hexString,
            "foreground": palette.foreground.hexString,
            "foregroundSecondary": palette.foreground.hexString,
            "foregroundMuted": palette.foregroundMuted.hexString,
            "iconSubtle": palette.iconMuted.hexString,
            "border": palette.border.hexString,
            "borderSubtle": palette.border.hexString,
            "separator": palette.border.hexString,
            "card": palette.card.hexString,
            "userBubble": palette.primary.hexString,
            "userBubbleForeground": palette.primaryForeground.hexString,
            "userBubbleForegroundMuted": palette.primaryForeground.hexString,
            "mdBody": palette.foreground.hexString,
            "mdStrong": palette.foreground.hexString,
            "mdLink": palette.focus.hexString,
            "mdBlockquoteBorder": palette.border.hexString,
            "mdBlockquoteBg": palette.groupedCard.hexString,
            "mdCodeBg": palette.groupedCard.hexString,
            "mdCodeText": palette.foreground.hexString,
            "mdHr": palette.border.hexString,
            "danger": palette.danger.hexString,
            "warning": palette.warning.hexString,
            "attentionSurface": palette.groupedCard.hexString,
            "statusRunning": palette.focus.hexString,
            "statusDone": palette.statusOnline.hexString,
            "statusFailed": palette.danger.hexString,
        ]
        let payload: [String: Any] = [
            "scheme": isDark ? "dark" : "light",
            "mathRenderingEnabled": true,
            "colors": colors,
            "typography": [
                "body": ["fontSize": 15, "lineHeight": 22],
                "small": ["fontSize": 13, "lineHeight": 18],
                "code": ["fontSize": 13, "lineHeight": 18],
                "headings": [21, 19, 17, 15, 15, 15],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }
}
#endif
