# 2026-12-19 · Native iOS Bots tab matches RN (TICKET-02, pass-2 U2 Bots rows)

Lane S2 (branch `goat2_nt_ios_s2_bots_tab`, base `goat2_native_ios_trunk`). RN truth: `apps/mobile/src/features/workspace/BotsTabScreen.tsx` and what it renders.

## What changed

- `apps/mobile-ios/Sources/Features/Bots/` rebuilt from RN: roster sections (main first, three default pins, six pins max, six rows before Show more ({count}) / Show less, `modules/goat-bot-roster/src/layout.ts:31-58`), visible Pin / Unpin buttons, status lines (`BotsTabScreen.rosterStatus.ts:109-124`), pending skeleton with "Syncing your bots and recent activity." (`BotsRosterPending.tsx`), "Pair your GOAT machine" card, offline / failed strip with Try again or Manage machines (`BotsTabScreen.tsx:860-952`), and the `+` New bot gate with its alert copy (`:624-649`).
- Deleted: row and face context menus, the "Message Bot" quick-prompt sheet with starter prompts, search/owned filters, the needs-you reorder, the per-bot Offline pill, pull to refresh (U1-35).
- Pins persist per machine under `goat.bots-pinned.v1` (null = no choice, [] = explicit empty, 64 machines, `mobileBotPinned.ts:7-63`); recency for the cap is kept in `goat.bots-pinned.v1.order`.
- New bot page sheet (`MobileBotProfileSheet.tsx` create mode): Cancel / New bot / Create, "Runs on" machine row, generated name (`goatBotNames.ts`), name validation, 16 face presets ported from `packages/bot-face/src/shapes.ts` with Shuffle, More → Purpose. Create calls `BotsTabRoutes.createBot`, which throws `coreBindingNotAttached("createBot")` until a host call exists.
- Navigation (#6525): bot taps select `GoatBot`, Add Environment and Manage machines open their Settings pages, each only once registered (`GoatNavigator.canOpen`). Until then Add Environment opens the pairing sheet and Manage machines the machine list.

## Decisions

- Main bot = `bot-main` or the first roster entry: `BotRosterItem` has no role field.
- Unread messages are not shown as owned asks; the roster item has no owned-ask count.
- The create request carries no colour: RN sends one only when colour editing is on, and native has no such flag yet.

## Missing client data and calls (for the FFI owners)

createBot (`MobileBotCreationForm.tsx:54-74`); bot role, face shape/colour, owned-ask count, latest-answer excerpt, working-since time (`rosterStatus.ts:67-124`); supportsMembers / canCreate (`BotsTabScreen.tsx:631-634`); display-only refresh, network status, per-member roster error (`:496-498,861-863,891-892`); per-machine model catalog and avatar upload / AI actions for the New bot sheet (`MobileNewBotModel.tsx`, `MobileBotProfileSheet.tsx:359-384`).

## Verification

`swift build -Xswiftc -warnings-as-errors` exit 0; `swift test` 648 tests, 0 failures on the trunk merge c46895250a; red-first `BotsTabParityTests` (14 tests / 67 failures on the stub), `BotsPinStoreRoundTripTests` failed on 332b51d6a7 and pass; `node scripts/check-discipline.ts origin/goat2_native_ios_trunk HEAD` 0 findings. Plan audit two rounds (FAIL → NEAR-PASS, folded); code review two rounds on gpt-6.1-terra xhigh (FAIL, FAIL); every remaining P1 fixed after round 2 with tests (BotsReviewRoundTwoTests), not re-reviewed under the two-round cap. Until the GoatBot route is registered (12A screen is on the trunk with a preview service only), a bot tap opens the bot conversation thread.

NOT RUN: simulator capture through Phone Use (no xcodegen on the build Mac for the app target; evidence is headless renders in the iOS Simulator test runner); GoatBot push end to end (screen not on the trunk yet).
