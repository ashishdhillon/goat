# Native iOS Terminal s6b

Base: `e07f88e40bcc67293c83de899379a1648d7afce3`.

Plan: match RN Terminal navigation, input, controls and access, using protocol methods with throwing defaults and preview implementations. Test input, target selection, permissions, persistence and close behavior, then verify the pushed SwiftUI screen with headless simulator renders.

The first slice ports terminal identifier allocation, key ordering and modifier encoding, bracketed compose paste, font size persistence and close confirmation copy. Their callers and the screen remain to be implemented.

Proof: `cd apps/mobile-ios && swift test --filter TerminalParityTests` executed 5 tests with 0 failures. The test file failed to compile before the helpers were added.

NOT RUN: full suite, warnings-as-errors builds, discipline check, simulator snapshots and live host checks.
