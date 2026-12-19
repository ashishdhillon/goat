# Five-path E2E script (RN reference, native to follow)

One script for the RN app and the native apps. Host: the isolated seeded GOAT Dev host from scripts/mobile-paired-e2e.ts plus the scratch Codex app-server fixture that holds one approval and one question open. Never the owner's real hub.

Each step names the tap target, the expected screen, the RN source and the RN reference capture (rn-golden/35886fd52328/ios-phone/<light|dark>/<capture>.png).

| Path | Step | Do | Expect | RN source | RN capture |
|---|---|---|---|---|---|
| P1 Pairing | 1 | Fresh install, launch the app (not paired) | Bots tab shows 'Pair your GOAT machine' card with Scan QR code | apps/mobile/src/features/workspace/BotsTabScreen.tsx:915-948 | Home--bots-unpaired |
| P1 Pairing | 2 | Open the scratch host's pairing link (goat2-dev://pair?pen=…; native: same payload with the native scheme) on the device | Sheet 'Pair another machine' with card 'Pair with this machine?', 'Unverified machine · <node id>', Continue pairing / Cancel | apps/mobile/src/features/connection/IncomingPenLinkCard.tsx:49 | Pair--confirm-unverified-invite |
| P1 Pairing | 3 | Tap 'Continue pairing' | Card 'Verification code' with the 6-digit code, 'Enter 6-digit code to verify', Cancel; waits for the host | apps/mobile/src/features/connection/PairingViewCard.tsx:165-559 | Pair--verification-code-waiting-approval |
| P1 Pairing | 4 | Host accepts the pairing (scripts/mobile-paired-e2e.ts or scratch answer_phone_pairing); allow notifications if asked | Card 'Machine paired · Ready to connect' with Done | apps/mobile/src/features/connection/PairingViewCard.tsx:361-397 | Pair--machine-paired-ready |
| P1 Pairing | 5 | Tap Done | Bots tab, machine pill 'All machines · 1/1', GOAT card shows running/finished summary | apps/mobile/src/features/workspace/BotsTabScreen.tsx | Home--bots-paired-default |
| P2 Thread list | 1 | Tap the Threads tab | Threads list: 'Priority (N)' section, rows with title, project 'goat-mobile-demo', status (Input, Approval, Working, Unread, age) | apps/mobile/src/features/home/HomeScreen.tsx:237 | Home--threads-paired-default |
| P2 Thread list | 2 | Tap the machine pill | Machines sheet: All / Needs you / Online / Offline chips, 'Demo Mac' row | apps/mobile/src/features/workspace (machines sheet) | Home--machines-sheet-all |
| P3 Thread feed | 1 | Open 'Fix flaky pairing retry' | Header title + 'goat-mobile-demo · Demo Mac', user bubble, 'Worked for …' fold collapsed, markdown answer with bullet list and file link, composer 'Ask anything' | apps/mobile/src/features/threads/ThreadRouteScreen.tsx:137 | Thread--fix-seed-finished-collapsed |
| P3 Thread feed | 2 | Tap 'Worked for …' | Work log expands: thinking, 'Looking at…', 'Searched the web 1 time, changed 1 file, and ran 1 command' | apps/mobile/src/lib/threadActivity.ts:1232-1285 | Thread--fix-seed-worklog-expanded |
| P4 Send a message | 1 | In 'Fix flaky pairing retry', tap the composer and type 'Is the retry fix merged' | Text in composer, Send button replaces live voice | apps/mobile/src/features/threads/ThreadComposer.tsx:140 | Thread--e2e-send-01-text-typed |
| P4 Send a message | 2 | Tap Send | User bubble appended at the bottom of the feed with a time | apps/mobile/src/features/threads/ThreadComposer.tsx | Thread--e2e-send-02-after-send |
| P4 Send a message | 3 | Wait for the turn | Reply 'Replay (dev) answered this prompt with its default turn.' under the bubble | apps/mobile/src/features/threads/ThreadRouteScreen.tsx | Thread--e2e-send-03-reply-shown |
| P5 Inbox approval and question | 1 | Tap the Inbox tab | 'Inbox 2', '2 need you', Grouped/Focus, chips All 2 / Approvals 1 / Questions 1, group 'Demo Mac' with the approval and the question | apps/mobile/src/features/workspace/InboxTabScreen.tsx:366 | Home--e2e-inbox-01-two-waiting |
| P5 Inbox approval and question | 2 | Tap Focus | Approval card 'Approval needed · App permission', command, Allow once / Allow session / Decline, Next / Open thread | apps/mobile/src/features/workspace/InboxTabScreen.tsx:92-219 | Home--e2e-inbox-02-focus-approval |
| P5 Inbox approval and question | 3 | Tap 'Allow once' | Approval resolves; count drops to 1 (RN note: with the Approvals filter active the list shows 'No matching requests' and no chip to clear it) | apps/mobile/src/features/workspace/InboxTabScreen.tsx:106 | Home--e2e-inbox-03-approval-allowed-next-question |
| P5 Inbox approval and question | 4 | Open the question thread 'Pick the release channel', choose 'Compact' | Question card 'User input needed · Fill in the pending answers', Compact selected, Submit answers enabled | apps/mobile/src/features/threads (user input card) | Thread--e2e-question-01-option-selected |
| P5 Inbox approval and question | 5 | Tap 'Submit answers' | Card collapses to 'Which layout should be used?: Compact'; Inbox count 0 | apps/mobile/src/features/threads (user input card) | Thread--e2e-question-02-submitted |

Verdict per path and platform: PASS when every step shows the expected screen; FAIL names the step, what the screen showed and the log lines.
