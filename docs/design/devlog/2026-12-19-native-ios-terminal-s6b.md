# Native iOS Terminal s6b

Base: `e07f88e40bcc67293c83de899379a1648d7afce3`.

Plan: match RN Terminal navigation, input, controls and access, using protocol methods with throwing defaults and preview implementations. Test input, target selection, permissions, persistence and close behavior, then verify the pushed SwiftUI screen with headless simulator renders.

Implemented a first pass of terminal identifier allocation, key ordering and modifier encoding, bracketed compose and clipboard paste, font-size persistence, close copy, route registration, client operation hooks and SwiftUI chrome. The view reads only snapshot output lines; it is not a VT terminal or a live output subscription. The preview project-script operation explicitly fails because no project script fixture is available. Reconnecting input is rejected visibly rather than queued. This is not ready to merge as RN parity.

RN references: `apps/mobile/src/features/terminal/TerminalHeader.tsx:63-149`, `TerminalOverlayControls.tsx:36-69,72-183`, `ThreadTerminalRouteScreen.tsx:117-140,202-205,545-569,600`, `terminalRouteHelpers.ts:32-45`, `terminalInput.ts:18-96`, `terminalClose.ts:9-23,38-57`, `TerminalComposeSheet.tsx:18-44,73-94`, `apps/mobile/src/features/threads/ThreadRouteScreen.tsx:883-950`.

Checks run during development: `swift test` executed 631 tests, 8 skipped, 0 failures; `swift build --build-tests -Xswiftc -warnings-as-errors` succeeded. Generic iOS Simulator `xcodebuild` with warnings as errors succeeded; an opt-in simulator snapshot test passed and wrote four headless previews. The screenshots show a remaining overlap between the fit pill and first output line on iPhone. `CALayer.render` does not prove live glass compositing or input behavior.

NOT RUN: live host and output streaming, real terminal emulation, Korean IME, paired-host device E2E, or a complete RN parity audit. This branch must not be treated as ready for merge.
