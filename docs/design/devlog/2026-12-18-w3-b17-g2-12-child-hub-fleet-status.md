# Child Hub Fleet status

## Goal

A Child whose Hub is offline or too old sees the limitation and its remedy in Settings > System > Fleet. The current
machine's row carries the same condition without adding noise to healthy machines or changing host behavior.

## Baseline & Audit Evidence

- Observed baseline: `5ff904673ea7e60b1090e64ea14ac999e771f056` (`origin/goat2`, 2026-12-18).
- Observed: `packages/contracts-rs/src/generated/FleetHostErrorReason.ts` already exposes `hub_unreachable` and
  `hub_too_old`; `apps/web/src/updates/MachineCheckNotices.tsx` already translates both with a next step.
- Observed: `apps/web/src/fleet/FleetScreen.tsx` already subscribes to the shared fleet update check, but before this
  slice used it only for version cells. The two Hub reasons produced no Fleet notice or machine-row status.
- Test-first proof on the baseline implementation: `pnpm --filter @goat2/web exec vitest run --project unit
  src/fleet/FleetScreen.versions.test.tsx` returned 2 failed / 4 passed. Both new Hub-state cases failed because
  `[data-fleet-hub-notice]` did not exist.

## Decisions

- Reuse the generated `FleetHostError` / `FleetHostErrorReason` contract types in
  `apps/web/src/fleet/fleetHubStatus.ts`; share its reason guard with the update dialog instead of adding another enum
  or reason set. No Rust or host changes.
- Keep the notice flat and silent for every other state. Use the existing long-form `fleetUpdates.machine.hub*`
  explanation, whole-fleet forced retry semantics, and raw host diagnostic behind a native Details disclosure.
- Put a short translated `Hub offline` / `Update Hub` line only on the current machine's Version cell. It replaces the
  usual second version line while active, preserving the fixed row height. The shared Tooltip primitive carries the
  full explanation.
- Add only the two short row labels to the nine existing locale catalogs. All other copy and actions reuse existing
  keys.
- Design review: no raised or nested surface (PHIL-01), healthy rows stay silent (PHIL-02), status color is limited to
  the failure dot/text (PHIL-03), fixed row geometry remains intact (PHIL-04), Details and Check again use quiet text
  actions (PHIL-05), the notice is one compact group (PHIL-06), and it precedes the graph and machine list (PHIL-07).

## Active Branches/SHAs

| Branch | Owner | Scope | Implementation SHA (2026-12-18) |
|---|---|---|---|
| `goat2_w3-b17-g2-12-child-hub-status` | W3-B17 / G2-12 | Web Fleet status, tests, locales | `97babdc8fa8d658099cd3aa2fe6a3926fec0a683` |

## Verification Proofs

All final checks below ran on implementation commit `97babdc8fa8d658099cd3aa2fe6a3926fec0a683`.

- `pnpm --filter @goat2/web exec vitest run --project unit src/fleet/FleetScreen.versions.test.tsx
  src/updates/updateEverything.logic.test.ts` -> 2 files passed, 25 tests passed.
- `pnpm --filter @goat2/web typecheck` -> passed.
- `pnpm check:i18n` -> 9 languages, 11,765 keys, 0 missing keys, 0 problems, 0 new hard-coded UI text.
- `pnpm lint:oxlint <all seven touched TypeScript files>` -> passed.
- `pnpm check:ratchets` -> passed; `react-effect-hooks` 139/139, `file-lines-over-1000` 0/0,
  `native-title-tooltips` 0/0, React Compiler bailout checks 0/0.
- `pnpm --filter @goat2/web exec playwright test e2e/fleet-child-hub.spec.ts --workers=1` -> 8 passed. The run used the
  existing cached Chromium executable override and saved light/dark screenshots of both Hub states in the lane scratch
  screenshot folder; screenshots are not committed.
- Visual inspection of the four Fleet screenshots -> both summaries, remedies, Details diagnostics, and short local-row
  labels are visible in light and dark without truncation or a nested card.

NOT RUN: Rust tests (no Rust files changed).

NOT RUN: full workspace test suite (targeted Web unit and browser coverage only).

NOT RUN: mobile simulator checks (`apps/mobile` untouched).

## Open Gaps

None for this slice.
