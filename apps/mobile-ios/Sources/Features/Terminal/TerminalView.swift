import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pushed terminal screen; RN TerminalHeader.tsx and TerminalOverlayControls.tsx.
public struct TerminalView: View {
    @Environment(\.goatPalette) private var palette
    @Bindable public var viewModel: TerminalViewModel
    private let attachOutput: (() -> Void)?
    @State private var showClose = false
    @State private var showCompose = false
    @State private var keyboardVisible = false

    public init(viewModel: TerminalViewModel, attachOutput: (() -> Void)? = nil) {
        self.viewModel = viewModel
        self.attachOutput = attachOutput
    }

    public var body: some View {
        content
            .background(palette.terminalCanvas.color.ignoresSafeArea())
            .tint(palette.terminalForeground.color)
            .navigationTitle("Terminal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Terminal").font(.headline).foregroundStyle(palette.terminalForeground.color)
                        if let cwd = viewModel.activeSession?.cwd {
                            Text(cwd).font(.caption).foregroundStyle(palette.terminalMuted.color).lineLimit(1)
                        }
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if viewModel.access.canOperate {
                        Button {
                            viewModel.browseMode.toggle()
                            if viewModel.browseMode { keyboardVisible = false }
                        } label: { Image(systemName: viewModel.browseMode ? "keyboard" : "eye") }
                        .accessibilityLabel(viewModel.browseMode ? "Resume typing" : "Browse mode")
                    }
                    options
                }
            }
            .task(id: ObjectIdentifier(viewModel)) {
                if case .idle = viewModel.loadState { await viewModel.loadRoute() }
            }
            .alert(closeCopy.title, isPresented: $showClose) {
                Button("Confirm", role: .destructive) { Task { await viewModel.closeTerminal() } }
                Button("Cancel", role: .cancel) { }
            } message: { Text(closeCopy.message) }
            .alert("Couldn't close terminal", isPresented: $viewModel.closeFailed) {
                Button("OK", role: .cancel) { }
            } message: { Text("Check the connection and try again.") }
            .sheet(isPresented: $showCompose) { TerminalComposeView(viewModel: viewModel) }
            .onChange(of: viewModel.browseMode) { _, browsing in
                if browsing { keyboardVisible = false }
            }
    }

    private var closeCopy: (title: String, message: String) {
        terminalCloseCopy(labels: [viewModel.activeSession?.metadata.title ?? "Terminal"])
    }

    /// RN TerminalHeader.tsx:63-149: text size, sessions, browse, open and close.
    private var options: some View {
        Menu {
            Section("Text size") {
                Button(String(format: "A- %.1f pt", max(6, viewModel.textSize - 0.5))) {
                    viewModel.adjustTextSize(-0.5)
                }.disabled(viewModel.textSize <= 6)
                Button(String(format: "A+ %.1f pt", min(14, viewModel.textSize + 0.5))) {
                    viewModel.adjustTextSize(0.5)
                }.disabled(viewModel.textSize >= 14)
            }
            ForEach(viewModel.sessions) { session in
                Button { Task { await viewModel.openSession(session.sessionID) } } label: {
                    Label {
                        Text(session.metadata.title)
                        Text("\(terminalMenuStatus(session.status)) · \(URL(fileURLWithPath: session.cwd).lastPathComponent)")
                    } icon: {
                        Image(systemName: session.sessionID == viewModel.activeSession?.sessionID ? "checkmark" : "terminal")
                    }
                }.disabled(!viewModel.access.canOperate)
            }
            Button {
                viewModel.browseMode.toggle()
                if viewModel.browseMode { keyboardVisible = false }
            } label: {
                Label { Text(viewModel.browseMode ? "Resume typing" : "Browse mode"); Text("Scroll and inspect without typing") }
                    icon: { Image(systemName: "eye") }
            }
                .disabled(!viewModel.access.canOperate)
            Button { Task { await viewModel.openSession(nextOpenTerminalId(listed: viewModel.sessions.map(\.sessionID), active: viewModel.activeSession?.sessionID)) } } label: {
                Label {
                    Text("Open new terminal")
                    Text("Start another shell in \(viewModel.activeSession.map { URL(fileURLWithPath: $0.cwd).lastPathComponent } ?? "this workspace")")
                } icon: { Image(systemName: "plus") }
            }.disabled(!viewModel.access.canOperate)
            Button(role: .destructive) { showClose = true } label: {
                Label { Text("Close terminal"); Text("Stops its shell and clears its history") }
                    icon: { Image(systemName: "xmark") }
            }
                .disabled(!viewModel.access.canOperate || viewModel.activeSession == nil)
        } label: { Image(systemName: "terminal") }
        .accessibilityLabel("Terminal options")
    }

    @ViewBuilder private var content: some View {
        switch viewModel.loadState {
        case .idle, .loading:
            GoatLoadingSkeletonView(label: "Opening terminal…", rowCount: 3)
        case .failed(let message):
            GoatErrorStateView(title: "Terminal unavailable", message: message, onRetry: { Task { await viewModel.loadRoute() } })
        case .loaded:
            if let session = viewModel.activeSession {
                terminal(session)
            } else {
                GoatEmptyStateView(symbolName: "terminal", title: "No terminal", subtitle: "Open a terminal to start a shell.")
            }
        }
    }

    private func terminal(_ session: TerminalSessionItem) -> some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if let message = viewModel.bannerMessage {
                    Text(message).font(.caption).foregroundStyle(palette.foregroundMuted.color)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(session.outputLines) { line in
                                Text(TerminalAnsiParser.plainText(for: line.text))
                                    .font(.system(size: viewModel.textSize, design: .monospaced))
                                    .foregroundStyle(palette.terminalForeground.color)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                        }.padding(12)
                    }.onChange(of: session.outputLines.last?.id) { _, id in
                        if !viewModel.browseMode, let id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
                .overlay(alignment: .topLeading) {
                    if session.status == .reconnecting {
                        Text(viewModel.pendingInputCount > 0 ? "Reconnecting… (\(viewModel.pendingInputCount) queued)" : "Reconnecting…")
                            .padding(8).background(palette.terminalCanvas.color, in: Capsule()).terminalGlass(palette: palette)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    let cols = max(1, Int((geometry.size.width - 24) / (viewModel.textSize * 0.6)))
                    let rows = max(1, Int((geometry.size.height - 60) / (viewModel.textSize * 1.25)))
                    if session.dimensions != TerminalDimensions(cols: cols, rows: rows) && viewModel.access.canOperate {
                        Button("Tap to fit (\(cols)×\(rows))") { Task { await viewModel.fitTerminal(cols: cols, rows: rows) } }
                            .padding(8).background(palette.terminalCanvas.color, in: Capsule()).terminalGlass(palette: palette)
                    }
                }
                if viewModel.browseMode {
                    HStack {
                        Text("Browse mode"); Spacer()
                        if let attachOutput { Button("Attach output", action: attachOutput) }
                        Button("Type") { viewModel.browseMode = false; keyboardVisible = true }
                    }.padding().terminalGlass(palette: palette)
                } else {
                    TerminalKeyBar(viewModel: viewModel, showCompose: $showCompose)
                    Button("Show keyboard") { keyboardVisible = true }
                        .disabled(!viewModel.access.canOperate)
                }
            }
            .background(TerminalKeyboardInput(isFocused: $keyboardVisible) { text in
                Task { await viewModel.writeTerminal(text) }
            }.frame(width: 1, height: 1).opacity(0.01))
        }
    }
}
