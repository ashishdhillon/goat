# Mobile connecting GOAT Bot face: goat2 typecheck recovery

## Goal
`origin/goat2` passes `pnpm -r typecheck` again, and the phone draws the GOAT Bot `connecting` face the way
web does.

## Baseline & Audit Evidence
- Baseline `5dceda2214` (2026-12-18). Observed: `pnpm -r --no-bail typecheck` exit 1 with exactly one error,
  `apps/mobile` `src/features/goat-bot/goatBotFace3d.ts(159,7)` TS2741, missing `connecting`.
- Inferred from code: #6249 (`9144f5800a`) added `connecting` to `GoatBotFaceState`
  (`packages/goat2-client/src/shared/botFaceHead.ts:9`) with half-lidded eyes at 0.72 eye opacity
  (`botFaceHead.ts:210`, `botFaceHead.ts:290`; web `apps/web/src/face/faceArt.ts:71`). #6260 (`19b78bcac5`)
  added the phone's split 3D head art with seven states only.
- Reported by the coordinator: `apps/mobile` `hubEnvironment.test.ts` and `useRetryEnvironment.test.tsx` fail to load
  on `5dceda2214`. Observed: both pass (10/10) on the exact base and inside the full mobile suite, so no change was
  made for them.

## Decisions
- Keep the phone's own art table (it already mirrors the shared art), add `connecting` with the same half-lid
  geometry, and apply `eyesOpacity` to both 3D eye layers in `GoatBotFace.tsx` (web dims its eyes wrapper).
- Guard drift with a test that compares every face state's phone art to the shared `goatBotSplitEyeArt`.

## Active Branches/SHAs
| Branch | Owner (lane/thread) | Scope | Tip or landed SHA (date) |
|---|---|---|---|
| `goat/8bfb014b` | typecheck recovery lane | mobile `goatBotFace3d.ts`, `GoatBotFace.tsx`, tests | `9d9c6db7fb` + devlog (2026-12-18) |

## Verification Proofs
- New `goatBotFace3d.test.ts` and the `GoatBotFace.avatar.test.tsx` opacity test: 3 failed with the base sources,
  all 17 in both files pass after the fix.
- `pnpm -r --no-bail typecheck` -> exit 0 after the fix.
- `apps/mobile` `vp test run --project unit --project react` -> 1194 files, 11906 passed, 1 skipped.
- oxlint on changed files, `pnpm check:ratchets`, `pnpm check:i18n`, `git diff --check`,
  `scripts/check-discipline.ts` -> all exit 0.
- NOT RUN: iOS Simulator Release Hermes boot and screenshot (handed to the coordinator's iOS QA).
- Review: `gpt-6.3-astra` (high) approved `9d9c6db7fb` with no P0/P1. Its P3 on the opacity test (a missing eye
  layer passed, and the first opacity was read instead of the effective last one) is fixed in the follow-up commit.

## Open Gaps
- P2 (pre-existing, reviewer): `apps/mobile/src/features/goat-bot/useMobileGoatBotFace.ts` does not pass
  `connecting` into the shared face resolver (`packages/client-runtime/src/goatBot/face.ts:147`), so the phone never
  shows the connecting face. Next step: wire the bot's connection state there, then close the P3 below.
- P3: member preset faces (`MobileBotFacePreset.tsx` `memberStateEyes`) draw `connecting` as idle, and the native
  roster head (`MobileBotRosterNativeView.tsx` `headArt`) ignores `eyesOpacity`; web draws both half-lidded. Mobile
  face resolution does not produce `connecting` yet, so neither is visible today.
