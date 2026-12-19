# 2026-12-19 Android lane A9: new-thread drafts and the new-task flow

Branch `goat2_nt_android_a9_new_task_drafts`, base `origin/goat2_native_android_trunk` at
`67b5a7b11abce9d97bafa8faabb81fba56fa59bc`, with lane A1's navigator (`origin/goat2_nt_android_a1_shell_nav` at
`98ae355bd1dc56a38b1431eaa7a89d6a6a397270`, PR #6547) merged in because the trunk did not contain it yet.
RN reference: `origin/goat2` at `deab308d6b9e75eb61784c7c8ec99a85159fcd94`, `apps/mobile/src`.

## Scope

The destinations behind New thread: the draft (RN `Thread` with draft params), `NewTaskProject`,
`NewTaskEnvironment`, `NewTaskBranch`, the `goat2://new?prompt=...` link, and the rule that New thread pushes the
draft, or Choose project when no project can be chosen (`features/layout/AdaptiveWorkspaceLayout.tsx:504-566`,
`Stack.tsx:820-828`). Entry points stay with lane A1.

## Plan

| Step | RN source | Native |
|---|---|---|
| New thread rule | `AdaptiveWorkspaceLayout.tsx:504-548`, `features/threads/new-task-project-selection.ts:253-305` | `features/newtask/NewTaskEntry.kt` `resolveNewTaskEntry`, `GoatNavigator.startNewTask` |
| Start locations | `features/threads/new-task-start-locations.ts` | `NewTaskEntry.kt` |
| Choose project | `features/threads/NewTaskRouteScreen.tsx`, `new-task-project-picker.ts` | `NewTaskProjectScreen.kt`, `NewTaskProjectPicker.kt` |
| Prompt links | `packages/shared/src/promptLinks.ts`, `features/prompt-links/*` | `NewTaskPromptLink.kt`, `NewTaskPromptLinkResolver.kt` |
| Draft | `features/threads/NewTaskDraftRouteScreen.tsx`, `NewTaskDraftScreen.tsx` | `NewTaskDraftScreen.kt`, `NewTaskDraftController.kt`, `NewTaskFlowStore.kt` |
| Environment and Branch | `features/threads/NewTaskContextPickerScreens.tsx` | `NewTaskContextPickers.kt` |
| Host calls | flow provider, outbox, vcs atoms | `core/NewTaskModels.kt`, `GoatCoreClient` defaults, `core/PreviewNewTaskStore.kt` |

## Decisions

- The draft reuses lane A3's `ThreadComposerBar`, `ComposerModelPickerSheet` and `ComposerAttachPickerSheet` as they
  are. The two sheets wrap themselves in `ModalBottomSheet`, so they cannot be the body of the `NewTaskThreadSettings`
  sheet route or the `NewTaskModelPicker` card; the draft opens them in place and those two routes stay unregistered.
- The project of a draft lives in the route params, so it survives activity recreation; text, branch and model live
  in an activity-scoped `NewTaskFlowHolder` view model.
- New task host calls are interface methods with defaults that fail as not attached
  (`UnboundGoatCoreClient.DEFAULT_UNBOUND_REASON`); the preview client has demo projects on the three demo hosts.

## Results (head of this branch)

- `:app:testDebugUnitTest :app:assemblePreviewDebug` exit 0: dev 312 tests, preview 315, production 312, 0 failures.
  New: `NewTaskEntryTest` 12, `NewTaskPickerAndLinkTest` 14, `NewTaskDraftControllerTest` 7, and
  `NewTaskFlowRobolectricTest` (preview flavor) walking draft, Choose project, Environment, Branch, Base branch, send,
  No project, Folder path, both prompt-link outcomes, compact height, not attached and no model, Light and Dark.
- `node --experimental-strip-types scripts/check-discipline.ts origin/goat2_native_android_trunk HEAD`: 0 findings.
- Headless renders: `apps/mobile-android/app/build/outputs/new-task-renders/`.
- NOT RUN: red-first runs. The logic was written before its tests and the tests' first run was green, so no failing
  run before the fix exists.
- NOT RUN: emulator or device run (no emulator on this host); live host (M3-INT client not linked).

## Not ported here

- NewTaskFiles, NewTaskFile: need a files screen scoped to a project folder (lane A6's ProjectFiles screen).
- NewTaskAttachment: native composer attachments carry no content to open.
- NewTaskThreadSettings, NewTaskModelPicker routes: need A3's picker as a sheet body (see Decisions).
- Pending-task editing, project clone banner, scratch project creation (`openScratch`) and incoming shares (U7-29,
  lane 12G's share inbox): no native host support yet. Fleet machines and pull-request lookups came in review round 1.

## Review round 1 (codex gpt-6.1-terra xhigh on 3264400627: 8 P1, 2 P2) and RN pass 5

Merged `origin/goat2_native_android_trunk` at `5454b173fc` (with A1's #6547), then at `b592a305e5` (lane A4's shared
components). RN reference for pass 5: `origin/goat2` at `17535a5d70` (#6520). One commit per finding, test first.

| Finding | Commit | Test (red first) |
|---|---|---|
| 1 New thread still called createThread | `e87082ae64` | `NewTaskListFiltersTest`, `NewThreadEntryPhone/TabletRobolectricTest` (red: the dock opened a new host thread) |
| 2 Drafts lost on process death | `64d059bccb` | `NewTaskDraftPersistenceTest` (red: compile) |
| 3 Back during checkout, composition scope | `5e46f72b72` | `NewTaskOperationLifetimeTest` (red: compile), `NewTaskCheckoutBackRobolectricTest` |
| 4 Loads cancelled, never retried | `db99f98e9e` | `NewTaskLoadLifetimeTest` (red: request counts) |
| 5 Cold link resolved too early | `6e21b581be` | `NewTaskLinkWaitTest`, `NewTaskColdLinkRobolectricTest` (red: compile) |
| 6 Dead attach sheet | `2b3e6ebb98` | flow test asserts no "Add attachment" |
| 7 draftId and machine dropped | `6787bef85c` | `NewTaskChooserTest` (red: compile) |
| 8 Send guards | `f6d8bd0b0d` | `NewTaskSendGuardTest` (red: compile) |
| 9 Branch search on the host | `daa4492e51` | `NewTaskBranchSearchTest` (red: compile) |
| 10 PR links use host lookups | `95cd574cef` | `NewTaskPullRequestLinkTest` (red: compile) |
| merge: palette AddProject params | `b339ad8ce6` | compile |
| R5-01 fleet start uploads first | `2215c6256c` | `NewTaskFleetStartTest` (red: compile) |
| R5-02 no dropped attachment | `acac7a96cc` | `NewTaskFleetRetryTest` (red: started with an upload missing) |
| R5-04 command id rotation | `ef249f83a3` | `NewTaskFleetCommandIdTest` (red: same id after a refusal) |

Then merged the trunk again at `d8123ac490` (lane A4 PR 2). Results on `8f5f9afbf8`: `:app:testDebugUnitTest
:app:assemblePreviewDebug` exit 0, dev 778, preview 778, production 778 tests and `contactSheetPreviewDebug` 20,
0 failures. `check-discipline` 0 findings.

- Robolectric stops delivering Compose frames while an indeterminate spinner runs (two renders 3 s apart show the same
  spinner angle), so `NewTaskCheckoutBackRobolectricTest` checks Back blocking and the saved result, and the picker
  closing after a checkout is covered by the flow test, where the checkout answers at once.
- R5-03 (upload progress and retry chips) is not done: a native draft cannot hold attachments until lanes A8 and A6
  add the imports, and the chips belong to lane A3's `AttachmentChip`.
- NOT RUN: emulator or device, live host (M3-INT not linked).

