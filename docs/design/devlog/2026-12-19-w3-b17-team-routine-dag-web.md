# W3-B17 team routine DAG web editor

Base: `3b1613c0ed` after the requested fast-forward merge of `feat/bot-sprint-w3-b17-dag-boards`.

## Plan and design audit

- Split `apps/web/src/settings/routines/TeamRoutinesPanel.tsx` into focused canvas, inspector, builder, card, run-store and client modules. Every new production module stays below 500 lines.
- Keep bot-only creation on the existing inline `goat-team-routine/v1` prompt. Save definitions with approval steps through `save_team_routine`, then create the schedule with `team-routine:v2/<id>` and `teamRoutineV2Ref`.
- Gate approval nodes, v2 scheduling and run controls on `host_status.teamRoutinesV2`. Catalog definitions have a separate delete action so the existing inline schedule-removal behavior remains unchanged.
- Use one raised canvas over a recessed tray, semantic surface and signal tokens, monochrome SVG edges, and an ordered stage list below 640 px. Run refreshes are explicit. No polling effect or new React effect hook is added.
- PHIL-01: only the canvas is raised in the editor. PHIL-02: ordinary run states stay quiet. PHIL-03: controls use neutral ink. PHIL-04: the inspector keeps its geometry across step kinds. PHIL-05: each field uses one control. PHIL-06: canvas, inspector and actions form separate optical groups. PHIL-07: narrow screens use the ordered stage list.

## Red-first evidence

`pnpm --filter @goat2/web exec vitest run --project unit src/settings/routines/dag/teamRoutineSave.test.ts src/settings/routines/dag/TeamRoutineRunsDrawer.test.ts src/settings/routines/dag/TeamRoutineDelete.test.tsx`

Initial result: exit 1. The save and run-store modules did not exist, and both delete/restore tests failed because the delete action did not exist. The save choice, optimistic decision and rollback, and undo-toast tests were therefore observed failing before implementation.

## Implementation

- `teamRoutineSave.ts` chooses the v1 or v2 flow and prevents schedule creation when the definition save fails.
- `teamRoutinesV2Client.ts` wires all five new host frames and maps conflict reasons without exposing run internals.
- `TeamRoutineRunsDrawer.tsx` keeps downstream steps pending during an optimistic answer, rolls back stale revisions, reloads, and preserves a short conflict message.
- `DagCanvas.tsx` provides focusable step cards, arrow-key movement, native Enter activation, Delete confirmation, topological layers and SVG dependency edges.
- `DagInspector.tsx` edits bot or approval details, dependencies, failure policy, approval wait, bot timeout and gate fields.
- The fake host has an opt-in `team-routines-v2` scene with a durable definition, waiting approval, revision checks and seven-day delete receipts.
- All nine `settings.routines` locale catalogs carry the new strings.

## Verification

- Focused unit and fake-host integration run after the module split: 6 files, 37 tests passed.
- Chromium `TeamRoutineDag.browser.test.tsx`: 1 test passed. It captures canvas, approval inspector, waiting-approval drawer and narrow stage list in Light and Dark. It also verifies the question and `Deciding…` remain visible during an unresolved answer.
- `pnpm check:i18n`: 9 languages, 11818 keys, 0 missing, 0 problems, 0 new hard-coded UI text.
- `node scripts/react-compiler-bailouts.ts` for the builder and card: clean, 0 bailouts.
- `pnpm --filter @goat2/client exec vitest run src/computerUsePermissions.test.ts`: 10 tests passed.
- `pnpm --filter @goat2/client typecheck`: exit 0. `pnpm --filter @goat2/web typecheck`: exit 0.
- `pnpm lint:oxlint` on every touched TypeScript and TSX file: exit 0.
- `node scripts/check-ratchets.ts`: exit 0. `device-action-and-frame-parity` is 0 / 0, `file-lines-over-1000` is 0 / 0, `react-effect-hooks` is unchanged at 139 / 139, and both compiler-bailout gates are 0 / 0.
- Screenshots were rendered into the browser harness output, copied to the requested external scratch directory, and visually inspected in Light and Dark. They are not committed.

NOT RUN: workspace-wide tests, packaged-app build, and live-host smoke. This delegate was asked for focused web checks and Chromium harness evidence, with no push or PR.
