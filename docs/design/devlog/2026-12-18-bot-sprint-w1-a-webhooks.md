# Bot sprint W1-A: webhook routines end to end (B-01, B-04, B-03 backend and contracts)

## Goal

A webhook routine can be created and changed from the owner's apps (WebSocket) and from agents
(MCP). It answers at its URL as soon as it is saved and again after a restart. It verifies the
common senders (URL token, GOAT 1 body HMAC, GitHub, Slack, Standard Webhooks / Svix), drops
repeated deliveries, and can capture a sample request and list, test and replay deliveries. The UI
in `apps/web/src/settings/routines/*` belongs to lanes W1-D and W1-E and is not touched here.

## Baseline & Audit Evidence

Baseline `origin/goat2` 441e3b2f40 (2026-12-18). Read on the baseline:

- WS create and update refused webhook routines
  (`crates/goat2-host-core/src/core/commands/execute_11_13.rs` @441e3b2f40 :123-130 and :251-259),
  as did MCP (`crates/goat2-host-mcp/src/mcp/call_pipeline/validate.rs` :737-761,
  `crates/goat2-host-ports/src/core/mcp_ops.rs` :405-437) and CLI `schedule run`
  (`crates/goat2-host-cli/src/cli/domains/schedule_cmd.rs` :170-175).
- The ingress gateway (`crates/goat2-host-core/src/gateway/mod.rs`) learned endpoints only from
  the manual admin POST `/api/gateway/webhooks`. No routine was ever registered.
- Gateway auth was HMAC only, with no URL-token mode although the contract documents one.
- Deliveries stored a summary row only, so nothing could be inspected or replayed.
- GOAT 1 (`apps/server/src/scheduledTasks`) puts the token in the path, answers 404 for a wrong
  token, and keeps redacted headers and query, a 64 KiB body and the rendered prompt per delivery
  (retention 50, plus 20 filtered).

Red first (observed). `token_mode_routine_is_live_at_its_url_without_manual_registration` in
commit 996b70a6d0 failed on the baseline behaviour with `left: 404, right: 200`. It passes on
be0a88fae7.

Plan audit by Grok 4.7 in 2 rounds. Round 1 returned FAIL with one P0 and four P1s. The P0 was that the path token would be copied
into the stored path and `{{request}}`. The P1s were that bot pause, resume and delete bypassed the
write hook, that removing the refusal also dropped the remote refusal, that an unknown scheme
string makes `production()` and so host start fail after a downgrade (and `webhook_deliveries`
needs its own column migration), and that new fields inside `deny_unknown_fields` structs break
older decoders. Round 2
resolved those, and its remaining precision items (404 wording, NULL `auth_mode`, legacy-valid
rows) were folded into the plan.

## Decisions

The lane made these without explicit guidance. Each one is visible in code and tests.

1. A routine without a signature authenticates with its URL token (path, `Authorization: Bearer`
   or `X-Webhook-Secret`). A signature selects one HMAC mode (`hmac` by default, `github`,
   `slack`, `standard_webhooks`), and HMAC modes ignore the path token. A wrong, missing or
   conflicting token and an unknown hook all answer 404, as in GOAT 1. HMAC failures keep 401.
2. Capture mode keeps the first fresh request received after it was armed (outcome `captured`,
   no run, no model call) and then switches itself off in the same database transaction. A request
   queued before arming, or one already admitted before a restart, runs normally. "Armed" is the
   task's last write, so an unrelated edit after arming moves that point forward.
3. Test and replay are owner actions. They skip the sender's credential check and go through the
   same durable outbox and intake as a real request. Replay refuses a body that was not stored
   whole (over 64 KiB or not UTF-8).
4. The URL token reaches the owner's WebSocket views only (`webhookPath`). MCP and agent JSON keep
   `webhookUrl` null with the existing reason and never carry the token.
5. `scheme`, `secret` and `captureMode` are write-only inside the closed schedule shapes, because
   older decoders deny unknown fields. Views carry `webhookAuth` and `captureMode` instead. A
   schedule sent back without them keeps the stored values, and changing the scheme needs the
   secret again.
6. A signed routine needs its secret on create. MCP `signature.secretRef` is spent by the save,
   after the write gate, and the raw value lives only in the gateway's secret store.
7. New gateway schemes are stored as `scheme='standard'` plus a nullable `auth_mode` column with
   fields an older binary accepts, so that binary fails closed and still starts. The new loader
   skips rows it does not recognise.
8. When the gateway sync fails after a committed routine save, the save returns an error that
   asks for another save. Bulk bot lifecycle writes log the failure instead, and boot reconcile
   repairs token-mode endpoints.
9. The `goat2-host-core` line budget holds because the routine sync and the WS frame handlers live
   in `goat2-host-ports` (`scheduled_tasks/gateway_sync.rs`, `scheduled_tasks/ws_webhooks.rs`) and
   request building lives in `goat2-host-gateway` (`webhooks::inbound_request`).
10. The pure helpers first proposed for `packages/goat2-client/src/shared/scheduledTaskWebhook.ts`
    were dropped. Nothing consumes them until the routines UI lands, and the unwired-seams ratchet
    forbids orphan exports. The UI lanes add helpers together with their consumers.

## Active Branches/SHAs

| Branch | Owner (lane/thread) | Scope | Tip or landed SHA (date) |
|---|---|---|---|
| `bot-sprint/w1-a-webhooks` | Lane W1-A | B-01, B-04, B-03 backend and contracts | PR head (2026-12-18) |

Commits are 996b70a6d0 (red-first regression), be0a88fae7 (implementation) and the devlog commit
after them. Subagents were Kimi 3.1 (gateway schemes, dedup and store) and Grok 4.7 (plan audit,
then TS contracts and client-runtime). The lane caught and fixed a fail-closed bug in the delegated
token compare (every token was rejected) through that slice's own tests before committing.

## Verification Proofs

Fresh on be0a88fae7, run sequentially per crate with `cargo test --no-fail-fast -p <crate>`.

| Crate or target | Result |
|---|---|
| goat2-contracts | 911 passed, 0 failed |
| goat2-host-gateway | 75 passed, 0 failed |
| goat2-host-ports | 394 passed, 0 failed |
| goat2-host-scheduler | 74 passed, 1 failed (pre-existing, see below) |
| goat2-host-mcp-catalog | 36 passed, 0 failed |
| goat2-host-mcp | 325 passed, 0 failed |
| goat2-host-mcp-dispatch | 603 passed, 15 failed at load average 19-26. The 15 rerun by exact name with `--test-threads=1`: 15 passed |
| goat2-host-ws | 529 passed, 0 failed |
| goat2-host-cli | 123 passed, 0 failed |
| goat2-host-bot | 332 passed, 11 failed at load average 70. The 11 rerun the same way: 11 passed |
| goat2-host-core | 628 passed, 20 failed under the same load. The 20 rerun the same way: 20 passed |
| goat2-engine-acp | 1121 passed, 0 failed with `timeout_kills_grandchild_process_group` skipped after it hung under load. That test alone: 1 passed |
| goat2-host `--test mcp_schedule` / `--test phone_ws` | 12 passed / 24 passed, 0 failed |

None of the load failures touch schedules or webhooks (bot model policy, session reset, actor
switch, memory and Slack runtime tests). The same crates passed with 0 failures in an earlier run
of nearly the same code today, before the host-core line-budget move.

Also on be0a88fae7: `cargo clippy --all-targets -- -D warnings` is clean for goat2-contracts,
goat2-host-gateway, goat2-host-ports, goat2-host-core, goat2-host-scheduler, goat2-host-mcp,
goat2-host-mcp-dispatch, goat2-host-ws, goat2-host-cli and goat2-host-bot. `cargo fmt --all` is
clean. `GOAT2_CONTRACTS_BLESS=1 cargo test -p goat2-contracts --test generated` and the plain run
pass 7 of 7. `node scripts/check-ratchets.ts` passes with `host-core-src-lines` at 91488 of 91495.
`node scripts/check-discipline.ts 441e3b2f40 HEAD` reports 0 findings, and
`node scripts/mcp-catalog-codegen.ts --check` reports in sync. `pnpm -r typecheck` and
`pnpm lint:oxlint` are clean. Package tests pass in full for @goat2/contracts (1102),
@goat2/client-runtime (5082) and @goat2/client (2605).

Pre-existing and not caused by this lane:
`cadence_tests::ticker_loop_backs_off_on_claim_error_and_empty_due_claim_and_wakes_on_notify_or_shutdown`
fails the same way at the baseline 441e3b2f40 on this machine (shutdown took 1.6 s against a 500 ms
bound).

NOT RUN: `cargo test --workspace`.
NOT RUN: `cargo test -p goat2-host` beyond `mcp_schedule` and `phone_ws`.
NOT RUN: Windows, mobile builds and the simulator (no `apps/mobile` change).
NOT RUN: CI, which runs on the PR with `ci:rust-test`, `ci:rust-full` and `ci:web`.

## Open Gaps

1. UI (lanes W1-D and W1-E) should show `webhookPath` joined to the host address, `webhookAuth`,
   the capture switch, deliveries, test, replay and rotate. The client methods exist in
   `packages/client-runtime/src/goat2/scheduledTasksMethods.ts`. A comment in
   `apps/web/src/settings/routines/globalSettings.ts` still cites the removed refusal.
2. There is no public URL yet. Without a GOAT Connect tunnel the sender must reach this host's own
   address, and relay delivery (signed receive time, GET/PUT/PATCH as in GOAT 1) is not wired.
3. MCP `schedule.run` still refuses webhook routines. Test requests come from the owner's apps and
   `goat2 schedule run`.
4. The stored GOAT 1 `dedupe.replayKey` and `coalesceKey` templates are kept but not applied.
   Deduplication uses the delivery id headers.

\n