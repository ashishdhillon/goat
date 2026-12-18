# Native iOS thread chrome (TICKET-07)

## Goal
The native iOS thread screen's nav bar matches RN: back, the thread title, then Git, Files, Terminal and the Thread
actions ellipsis on a phone (Files, Git, Terminal menu on an iPad split view), with RN's Git menu and Thread actions
menu, Find in thread and the Board sheet. The fabricated second bar of Diff / Files / Terminal / PRs capsules is gone.

## Baseline & Audit Evidence
- Baseline: `goat2_native_ios_trunk` at e7a04deceb (2026-12-19), merged up to 515bb36fae.
- Observed (read): `apps/mobile-ios/Sources/Features/Thread/ThreadDetailView.swift:100-185` at e7a04deceb rendered the capsule strip and
  presented Diff, Files, Terminal and PRs as sheets.
- RN truth at origin/goat2 65516bca12: `ThreadGitControls.tsx:443-519`, `ThreadHeader.tsx:55-134`,
  `useThreadHeaderOptions.tsx:37-50,126-142`, `ThreadRouteScreen.tsx:616-623,952-1005,1228-1244`,
  `packages/goat2-client/runtime/state/gitActions.ts:119-338`, `MobileBoardSheet.tsx:39-90`, `ConversationFindBar.tsx:136-239`.
- Observed (read): `@react-navigation/native-stack` 7.21.0 `useHeaderConfigProps.tsx:397-401` reverses `headerRightItems` before
  UIKit, so RN's array order is the visual order.
- Pass-2 rows: U3-34 as written is false (RN shows Load older inside the second row whenever `older.hasMore`); the real delta
  was the row gate. U3-35 and U3-36 confirmed against the trunk files.

## Decisions
- Destinations are closures (`ThreadChromeDestinations`); the thread screen presents only Find and Board. A control whose
  destination is not wired stays out of the toolbar; `ThreadHeaderLogic.waitingDestinations` names it (brief: no dead buttons).
- Header data is a new client call `loadThreadChrome(threadID:)`; unbound clients throw `coreBindingNotAttached` and the
  header keeps RN's loading state (git status "Checking status").
- The Git quick-action rules are ported to Swift (`ThreadGitMenuModel.swift`); the iOS package links no client FFI today.
- Floating control: lane 12B's types are canonical (coordinator ruling 2026-12-19); this lane mounts it after 12B reaches
  the trunk. `JumpToBottomPill` stays until then.
- Copy thread needs the composer-context clipboard contract; it is a destination, waiting on its owner.

## Active Branches/SHAs
| Branch | Owner (lane/thread) | Scope | Tip or landed SHA (date) |
|---|---|---|---|
| goat2_nt_ios_s6_thread_chrome | s6 thread chrome | PR #6524 to goat2_native_ios_trunk | a068e8473c (2026-12-19) |

## Verification Proofs
- Observed: pure logic tests (`ThreadChromeLogicTests.swift`, 29 cases) compiled with swiftc and a local XCTest shim -> 29 run,
  0 failures, at a068e8473c. Three mutations (split order, pull gate, draft/remote gate) each turn the matching tests red.
- Observed: `node scripts/check-discipline.ts origin/goat2_native_ios_trunk HEAD`-> 0 findings.
- Plan audit: round 1 FAIL (folded/rebutted), round 2 NEAR-PASS, no P0/P1.
- NOT RUN: swift test, the -warnings-as-errors builds, the iOS simulator compile, headless and simulator evidence (no Xcode on
  the lane's Mac or the Mac mini; the repo CI has no mobile-ios job).

## Open Gaps
1. Run the Xcode checks and upload evidence on a Mac with Xcode.
2. Map destinations to the shell navigator's routes when goat2_nt_ios_s1_shell_nav reaches the trunk.
3. Mount lane 12B's floating control and build its status label when goat2_wave12b_ios_agent_awareness_triggers lands.
4. Find bar Load older and Search history wait on the feed lane's history paging (U3-31).
5. `ThreadBoardScreenView.swift` is over the 600-line cap on the trunk (733 lines, 722 after this change).

