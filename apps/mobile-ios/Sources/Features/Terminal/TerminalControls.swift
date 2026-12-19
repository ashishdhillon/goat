import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// RN TerminalOverlayControls.tsx:36-69,208-258 and terminalInput.ts:18-24.
struct TerminalKeyBar: View {
    @Environment(\.goatPalette) private var palette
    @Bindable var viewModel: TerminalViewModel
    @Binding var showCompose: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(terminalToolbarKeys(isMac: viewModel.access.isMac), id: \.self) { key in
                    Button(key) { activate(key) }
                        .font(GoatTokens.Typography.mono)
                        .frame(minWidth: GoatTokens.Layout.minTouchTarget, minHeight: GoatTokens.Layout.minTouchTarget)
                        .foregroundStyle(palette.terminalForeground.color)
                        .background(isActive(key) ? palette.terminalMuted.color.opacity(0.35) : .clear)
                        .accessibilityAddTraits(isActive(key) ? .isSelected : [])
                }
            }.padding(.horizontal, 8)
        }
        .disabled(!viewModel.access.canOperate)
        .terminalGlass(palette: palette)
    }

    private func isActive(_ key: String) -> Bool {
        if key == "ctrl" { return viewModel.pendingModifier.pending == .ctrl }
        if key == "alt" || key == "cmd" { return viewModel.pendingModifier.pending == .meta }
        return false
    }

    private func activate(_ key: String) {
        switch key {
        case "ctrl": viewModel.pendingModifier.toggle(.ctrl)
        case "alt", "cmd": viewModel.pendingModifier.toggle(.meta)
        case "compose": showCompose = true
        case "browse": viewModel.browseMode = true
        case "clear":
            viewModel.pendingModifier = TerminalPendingModifier()
            Task { await viewModel.clearScrollback() }
        case "paste":
            #if canImport(UIKit)
            if let text = UIPasteboard.general.string { Task { await viewModel.writeTerminal(terminalPlainPaste(text)) } }
            #endif
        default:
            let sequences = ["↑": "\u{1b}[A", "↓": "\u{1b}[B", "←": "\u{1b}[D", "→": "\u{1b}[C",
                             "esc": "\u{1b}", "tab": "\t", "home": "\u{1b}[H", "end": "\u{1b}[F",
                             "pgup": "\u{1b}[5~", "pgdn": "\u{1b}[6~"]
            Task { await viewModel.writeTerminal(sequences[key] ?? key) }
        }
    }
}

/// RN TerminalComposeSheet.tsx:18-44,73-94 sends one bracketed paste.
struct TerminalComposeView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: TerminalViewModel
    @State private var text = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Type or dictate multi-line input, then send as a single paste.")
                    .font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $text).frame(minHeight: 168).accessibilityLabel("Terminal input")
                HStack {
                    Button("Paste") { send(false) }.disabled(text.isEmpty)
                    Spacer()
                    Button("Send & Enter") { send(true) }.disabled(text.isEmpty)
                }
                Spacer()
            }.padding().navigationTitle("Compose command")
        }
    }

    private func send(_ enter: Bool) {
        let payload = terminalBracketedPaste(text, sendEnter: enter)
        Task { if await viewModel.writeTerminal(payload) { dismiss() } }
    }
}

/// Floating chrome uses native glass on iOS 26 and a material rim on older systems.
private struct TerminalGlass: ViewModifier {
    let palette: GoatColorPalette
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, *) {
            GlassEffectContainer { content.glassEffect(.regular, in: .capsule) }
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth))
        }
    }
}

extension View {
    func terminalGlass(palette: GoatColorPalette) -> some View { modifier(TerminalGlass(palette: palette)) }
}

#if canImport(UIKit)
/// Software keyboard forwards input directly to the PTY (ThreadTerminalRouteScreen.tsx:545-569).
struct TerminalKeyboardInput: UIViewRepresentable {
    @Binding var isFocused: Bool
    let onInput: (String) -> Void
    func makeUIView(context: Context) -> TerminalInputField {
        let field = TerminalInputField()
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        return field
    }
    func updateUIView(_ field: TerminalInputField, context: Context) {
        field.onInput = onInput
        if isFocused && !field.isFirstResponder { field.becomeFirstResponder() }
        if !isFocused && field.isFirstResponder { field.resignFirstResponder() }
    }
}
final class TerminalInputField: UITextField {
    var onInput: ((String) -> Void)?
    override func insertText(_ text: String) { onInput?(text == "\n" ? "\r" : text) }
    override func deleteBackward() { onInput?("\u{7f}") }
}
#else
struct TerminalKeyboardInput: View {
    @Binding var isFocused: Bool
    let onInput: (String) -> Void
    var body: some View { EmptyView() }
}
#endif
