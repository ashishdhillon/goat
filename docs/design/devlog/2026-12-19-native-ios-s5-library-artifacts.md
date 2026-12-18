# Native iOS S5: Library tab and Artifacts browser (2026-12-19)

Lane S5, branch `goat2_nt_ios_s5_library_artifacts`, base `goat2_native_ios_trunk` 515bb36fae.
Tickets: TICKET-05, TICKET-12 (Library part), U1-24, U1-35 (Library), U2-29..U2-35, U5-42, U5-43.

## What changed
- Library (`apps/mobile-ios/Sources/Features/Library/`): RN `LibraryTabScreen.tsx` behaviour. Opens on Memory
  (`:132`), per-segment search copy (`:339-351`), Files lists projects with "{workspaceRoot} · N threads"
  (`:547-591`), Memory mounts a port of `HostMemoryBrowser.tsx` (connect, unavailable, loading, error, list, folder,
  reader with fact badges) or the denied card when capabilities are known off (`:451-478,636-698`), Artifacts mounts
  the artifacts browser (`:511-546`). Machine chip: one machine is static, several open Machines, none opens Add
  Environment (`:274-279,418-447`). No pull to refresh. Library-only machine pick remembered under
  `goat.library.machine.v1`.
- Artifacts (`Features/Artifacts/`): RN `artifactsModel.ts` model, `ArtifactsBrowser.tsx` list and viewer, pushed
  Artifact screen (`ArtifactViewerScreen.tsx`), Share / Versions / More sheets (U5-42, U5-43). The 10F view model,
  preview service and record-based turn item init are gone; turn types moved unchanged to `TurnArtifactModels.swift`.
- Client seams `GoatLibraryClientProtocol` and `GoatArtifactsClientProtocol`. A core client opts in by conforming.
  Without one the Library shows RN's own answers for a session that lacks the methods.
- Hook outside ownership: `Features/Workspace/WorkspaceViewModel.swift` `librarySegment` default `.memory`.

## Decisions
- Projects call is non-throwing: RN reads projects from a synced atom with no error path.
- Unattached capabilities answer `[]` (session exists, method missing) so a connected machine shows the denied card,
  as RN does; a machine that is not online shows "Connect to {machine} to browse memory".
- No artifact cache on iOS yet: disconnected shows the connect card and every shown list is Live.
- Pure grouping and reader rules are Swift (`HostMemoryModels.swift`, `HostMemoryReader.swift`,
  `ArtifactsModels.swift`). The charter puts rules in `goat2-client-core`; they move there with the FFI calls.
- Project Files stays the existing Files sheet: `FilesBrowserView` wraps its own `NavigationStack`, so it cannot be
  pushed until the Files rebuild (TICKET-18).

## Audits and reviews
- Plan audit: codex xai/grok-4.7 high, FAIL with 6 P1, folded or rebutted in
  `devlog/_plan/261219_s5_library_artifacts/010_phase1.md` (local plan unit).

## Verification
- `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`: 407 tests, 0 failures, 3 skipped (opt-in renders).
- `swift build -Xswiftc -warnings-as-errors --build-tests`: exit 0.
- `xcodebuild build -scheme GoatMobileiOS -destination 'generic/platform=iOS Simulator'`: exit 0.
- `node scripts/check-discipline.ts origin/goat2_native_ios_trunk HEAD`: 0 findings.
- Red first: `testLibraryOpensOnMemoryLikeRN` fails on the old `.files` default ("files" is not equal to "memory").

## Not ported (needs a core call or a model field)
- Artifact offline cache (`artifactsCache.ts`, `useArtifactCache.ts`): "Cached copy" badge and offline reading.
- Remote machine keys (`parseRemoteMachineKey`): "Files/Memory/Artifacts are not available for this machine."
- GOAT 1 `MobileBotLibrary` / `MobileBotMemory` (gated on `goatBotLibrary` / `goatBotNotes` server capabilities).
- Machine ordering by pin rank and latest activity (no such fields on `MachineSummary`).
