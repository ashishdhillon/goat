import SwiftUI

/// Single-item Focus triage (`InboxTabScreen.tsx` focus block).
struct InboxFocusView: View {
    @Environment(\.goatPalette) private var palette
    @Bindable var viewModel: InboxViewModel
    let item: InboxDecisionItem
    let position: Int
    let total: Int
    let machineLabel: String
    let queue: [InboxDecisionItem]
    let routes: InboxRoutes
    let client: any GoatCoreClientProtocol
    let onRefresh: @MainActor () async -> Void
    let onOpenThread: () -> Void

    var body: some View {
        let showsNext = inboxFocusShowsNext(position: position, queueCount: total)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(palette.attention.color)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                // RN WorkspaceBotGlyph shape="goat" size 18 (InboxTabScreen.tsx:1077).
                GoatBotGlyphView(size: 18, inkColor: palette.icon.color, eyeColor: palette.screen.color)
                    .accessibilityHidden(true)
                Text("\(item.threadTitle ?? "GOAT") · \(machineLabel)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.foregroundMuted.color)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(inboxFocusStatusLabel(position: position, total: total))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
                    .goatTabularDigits()
            }
            .padding(.horizontal, 4)
            if let parent = item.parentTitle, !parent.isEmpty {
                Text("Asked by an agent in \(parent)")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
                    .padding(.horizontal, 4)
            }
            if item.routedToParent {
                Text("\(item.parentTitle ?? "Its parent agent") is handling this first. You can still answer.")
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foregroundMuted.color)
                    .padding(.horizontal, 4)
            }
            if let escalation = item.escalation {
                Text("Handed to you by \(escalation.by): \(escalation.reason)")
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foregroundMuted.color)
                    .padding(.horizontal, 4)
            }
            focusBody
            if let error = viewModel.itemErrors[item.id] {
                Text(error)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.danger.color)
            }
            HStack(spacing: 8) {
                if showsNext {
                    Button("Next") { viewModel.advanceFocus(in: queue) }
                        .buttonStyle(.bordered)
                        .disabled(viewModel.inFlightItemIDs.contains(item.id))
                }
                Button("Open thread", action: onOpenThread)
                    .buttonStyle(.bordered)
            }
            Text("To answer with attachments, open the thread.")
                .font(.system(size: 12))
                .foregroundStyle(palette.foregroundMuted.color)
                .padding(.horizontal, 4)
        }
    }

    private var focusBody: some View {
        InboxExpandedBody(
            viewModel: viewModel,
            item: item,
            queue: queue,
            routes: routes,
            client: client,
            onRefresh: onRefresh,
            onOpenThread: onOpenThread,
            presentation: .focus
        )
    }
}
