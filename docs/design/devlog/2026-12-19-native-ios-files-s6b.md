# Native iOS Files s6b

## Goal and baseline

Rebuild the native Files tree and first file-viewer slice against RN behavior. Base:
`e07f88e40bcc67293c83de899379a1648d7afce3`. RN references include
`apps/mobile/src/features/files/ThreadFilesHeaders.tsx:20-55`,
`apps/mobile/src/features/files/ThreadFilesRouteScreen.tsx:100-118,203-225,751-859`, and
`apps/mobile/src/features/files/useWorkspaceNewFolder.tsx:23-26,61-77`.

## Work and decisions

- Added route wrappers, expandable tree, search, new-folder sheet, and separate file screen in
  `apps/mobile-ios/Sources/Features/FilesBrowser/`. Existing browser initializers remain available.
- Added host operations with unconfigured defaults, cutover gating and preview support in
  `apps/mobile-ios/Sources/Protocols/`. Live core binding is another lane's work.
- Added opt-in simulator snapshots and behavior tests under `apps/mobile-ios/Tests/GoatMobileiOSTests/`.

## Evidence and remaining work

- `swift test`: 627 tests, 8 skipped, 0 failures on the working tree after the UI changes.
- `swift build --build-tests -Xswiftc -warnings-as-errors`: passed on the working tree.
- Generic iOS Simulator `xcodebuild` with Swift warnings as errors: passed on the working tree.
- Simulator `FilesSnapshotTests`: passed; inspected eight headless tree, Markdown, and source PNGs in light and dark.
- NOT RUN: live-host permission, remote context and reconnect checks; this base has no live core binding.
- SVG image rendering remains open: RN sends SVG to its web renderer (`ThreadFilesRouteScreen.tsx:188-189`),
  whose navigation and egress lockdown is deferred to the follow-up slice. Image full-screen presentation is not implemented; busy-state tests and live visual parity also still need verification. Treat this work as incomplete until resolved.

- File operations still expose thread ID only; machine/project/cwd scoping needs live-binding verification.
