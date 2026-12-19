import SwiftUI

/// RN `FileTreeBrowser.tsx` and `PierreEntryIcon.tsx`: expand folders in place and use Pierre glyphs.
struct FileTreeRowView: View {
    @Environment(\.goatPalette) private var palette
    let entry: FileTreeEntryItem
    let baseDepth: Int
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Spacer().frame(width: CGFloat(max(0, entry.depth - baseDepth)) * 14)
                if entry.kind == .directory {
                    Image(systemName: entry.expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 14)
                } else {
                    Spacer().frame(width: 14)
                }
                GoatFileEntryGlyph(path: entry.path, kind: entry.kind == .directory ? .directory : .file)
                Text(entry.name).font(GoatTokens.Typography.rowTitle).lineLimit(1)
                Spacer()
            }
            .foregroundStyle(entry.ignored ? palette.foregroundMuted.color : palette.foreground.color)
            .frame(minHeight: GoatTokens.Layout.minTouchTarget)
            .contentShape(Rectangle())
            .padding(.horizontal, 12)
            .background(isSelected ? palette.groupedCard.color : Color.clear)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.kind == .directory ? "\(entry.name), folder, \(entry.expanded ? "expanded" : "collapsed")" : "\(entry.name), file")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// RN `NewFolderSheet.tsx:28-110` and `useWorkspaceNewFolder.tsx:82-88`.
struct NewFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.goatPalette) private var palette
    @Bindable var viewModel: FilesBrowserViewModel
    let location: String
    @State private var name: String
    private let initialName: String

    init(viewModel: FilesBrowserViewModel, location: String) {
        self.viewModel = viewModel
        self.location = location
        let initial = viewModel.selectedDirectoryPath.isEmpty ? "" : viewModel.selectedDirectoryPath + "/"
        self.initialName = initial
        _name = State(initialValue: initial)
    }

    var body: some View {
        NavigationStack {
            Form {
                Text("New folder in \(location)")
                TextField("Folder name", text: $name)
                    .autocorrectionDisabled()
                    .disabled(viewModel.isCreatingFolder)
                    .onChange(of: name) { _, _ in viewModel.clearFolderError() }
                Text("Use / for nested folders, like a/b.").font(.caption)
                if let error = viewModel.folderError { Text(error).foregroundStyle(palette.danger.color) }
                Button {
                    Task { if await viewModel.createFolder(name) { dismiss() } }
                } label: {
                    if viewModel.isCreatingFolder { ProgressView() } else { Text("Create") }
                }
                .disabled(viewModel.isCreatingFolder || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (NewFolderPath.normalize(initialName) != nil && NewFolderPath.normalize(name) == NewFolderPath.normalize(initialName)))
            }
            .navigationTitle("New folder")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}
