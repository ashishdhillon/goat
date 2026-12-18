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
                Image(systemName: "circle.hexagongrid")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(palette.icon.color)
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
            if item.kind == .userInput {
                Text("Answer to continue")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.foreground.color)
            }
            InboxExpandedBody(
                viewModel: viewModel,
                item: item,
                queue: queue,
                routes: routes,
                client: client,
                onRefresh: onRefresh,
                onOpenThread: onOpenThread
            )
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
        }
    }
}
