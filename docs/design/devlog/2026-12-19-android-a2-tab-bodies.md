# Android lane A2: the four tab bodies (Bots, Threads, Inbox, Library)

Lane lead: Opus 5.5 high (GOAT thread on the Mac Studio). Base `origin/goat2_native_android_trunk` 627b50bee6.
Spec: RN at `origin/goat2` `apps/mobile/src/**`, Android variant. Charter: Native Port Charter 2026-12-19.

## Scope

| Slice | Branch | Pass 1 | Pass 2 |
|---|---|---|---|
| Bots | `goat2_nt_android_a2_bots_tab` | TICKET-07, TICKET-12 (bot tap leaves the coding thread screen) | U2-01..U2-06 |
| Threads | `goat2_nt_android_a2_threads_tab` | TICKET-08, TICKET-09 | U2-07..U2-19, U2-33, U1-37 (Threads filter half) |
| Inbox | `goat2_nt_android_a2_inbox_tab` | TICKET-10 | U2-21..U2-25 |
| Library | `goat2_nt_android_a2_library_tab` | TICKET-11, TICKET-14 | U2-26..U2-32 |

U2-20 folds into U1-37. The shell half of U1-37 (`WorkspaceShell.kt` clearing the open thread) is lane A1.
U2-30 (Artifacts browser) is listed under 11e in pass 2, but 11e has no pushed commits and the brief puts the
artifacts browser in this lane, so Library ports it.

## Shared pieces (built once, in the Bots branch, pushed early)

- `ui/features/fleet/`: `MachinePill` (RN `features/fleet/MachinePill.tsx`), `FleetSwitcherSheet` as a Material 3
  `ModalBottomSheet` (RN `features/fleet/FleetSwitcherSheet.tsx`), and `FleetSelectionStore` (selected machine,
  pinned and recent ids, persisted like RN `goat.fleet.ui.v1`, `features/fleet/fleetModel.ts:20,523-812`).
  Threads and Inbox use the global selection. Library keeps its own pick (RN `LibraryTabScreen.tsx:262-272,421-447`).
- Tab header content: RN draws each tab's header inside the tab screen (`WorkspaceTabHeader` with a title node and a
  trailing node). Native keeps the shell's `WorkspaceTabHeader` (lane A1) and gains one hook, a composable title
  slot. Each tab ships `<Tab>TabHeaderTitle` and `<Tab>TabHeaderTrailing` composables in its own feature folder.
- Navigation: until lane A1's `GoatNavigator` is on the trunk, every destination is a lambda parameter of the tab
  screen. The shell passes existing destinations only (Pairing overlay for RN `SettingsEnvironmentNew`, the thread
  overlay for a thread). Destinations with no native screen yet stay lambdas the shell does not wire; READY lists them.

## Client seams

The live app runs `UnboundGoatCoreClient` (no hosts), so on device every tab shows RN's no-machine state. New data
and actions go behind small per-tab interfaces in `core/` that `PreviewGoatCoreClient` implements with fixtures
(debug demo launch) and the unbound client does not. A tab whose seam is missing shows RN's own answer for a
session without that method, never an invented one. READY lists each missing call with its RN call site.

## Rules kept from RN that the tests pin

- Bots: roster split (main leads, saved pins or first three, max 6, 6 rows before Show more), pins per machine
  persisted and an empty list stays empty (`modules/goat-bot-roster/src/layout.ts:32-58`,
  `features/goat-bot/mobileBotPinned.ts`), status line (`BotsTabScreen.rosterStatus.ts:105-133`).
- Threads: shelf order and collapse, filter persistence (machine and project saved, Terminals for the session),
  action sets by row state.
- Inbox: kind chips hide zero counts except All, one open row in Grouped, Grouped default, Focus only when non-empty.
- Library: Memory is the default segment, machine control for zero, one or several machines.

## Process

PABCD per slice. Workers: `task.create` codex `gpt-6.1-terra` high. Audit and review: fresh codex `gpt-6.1-terra`
xhigh. At most two subagents at once. One Gradle build on the machine at a time (`/tmp/goat2-gradle.lock`).
Evidence: headless Robolectric renders on the demo launch, Light and Dark, uploaded with
`scripts/pr-evidence-upload.sh` from each PR head.

## Progress

- 2026-12-19: plan written. Bots and Library dispatched first.

