# Bot sprint W2-B08: external bot HTTP API (B-08)

## Goal
A bot's owner can turn on an HTTP API for that bot in Settings > Bots and hand the one-time
`gbak_` key to an outside program. The program sends `POST /v1/bots/{bot_id}/messages` and gets the
bot's reply (`200`, waiting up to 50 s by default) or `202` with the thread to poll with
`GET ?thread=`. By default the turn is confined (`ExecutionFence::BotApiConfined`: no tools, no MCP,
no memory, approval-required). With "acts as owner" on, it runs as the owner would, and a withdrawn
grant or a replaced key stops it at every check point.

## Baseline & Audit Evidence
- Started from origin/goat2 `7bb52514635` (2026-12-18), rebased onto `534cb24f3c` (no file overlap).
- Observed: the gateway router is built in `crates/goat2-host-core/src/gateway/mod.rs` and merged by
  `crates/goat2-host/src/server.rs`; `Host::wait_reply` (`core/peer_exec.rs`) follows one input's run to
  replied, needs-human, failed or timeout; `EngineFactory::start_strict_mcp_session` was the closest
  existing isolated launch; `bot::tools::refusal` is called at run start (`actor/permit.rs`) and right
  before the send (`actor/begin_run.rs`).
- Observed: `scripts/ratchets.json` `host-core-src-lines` (91495, may only go down) left 9 lines of
  slack, and `host-core-inner-fields` is at its ceiling (50).
- Observed: no `$cxc-loop` skill on this Linux VM; the lane followed Plan, Audit, Build, Check, Done
  by hand.
- Observed: kache is absent on this VM (expected). The first `cargo` call synced the pinned toolchain
  from `rust-toolchain.toml` by itself; no rustup command was run. `scripts/disk-preflight.sh`
  reported only the missing kache and OpenSSL dev headers; disk was not short.

## Decisions
- Layers (lane): the pure key store, caps, audit, the stamp rule (`check_stamp`), `run_refusal` and
  the Settings op executor live in `goat2-host-gateway` (layer 2, `gateway/bot_api.rs`). The HTTP
  routes and the Settings frame live in `goat2-host-ws` (layer 6, `bot_api_http.rs`, `bot_api_ws.rs`),
  mounted once in `crates/goat2-host/src/server.rs`. host-core grows by 8 lines: the stamp check inside
  `bot::tools::refusal`, that refusal again in `turn_start_refusal` (the final dispatch decision),
  `Providers::start_factory` in `permit.rs` and `WsHost::bot_api_data_dir`. The approved spec placed
  the host half in `core/bot_api_host.rs` with the mount in `gateway/mod.rs`; the host-core line
  ratchet does not allow that.
- Confinement (lane): one enum, enforced at four boundaries. (1) Run start, final dispatch and the
  launch itself: `run_refusal` (the launch check is `ApiGateFactory`, which wraps every API-stamped
  thread, owner or confined, and never hands out a warmed process). (2) Engine launch: a fenced
  thread's factory is also wrapped in `ConfinedFactory`
  (`goat2-host-engines/src/providers/bot_api_confined.rs`): every start goes through
  `EngineFactory::start_bot_api_confined` with the MCP endpoint and servers, skills and subagents
  removed, approval-required and fixed confined instructions; no warmed process, no memory send gate.
  (3) MCP: `grant()` in `goat2-host-mcp-dispatch` never answers for a fenced thread. (4) Driver gate:
  `supports_bot_api_confinement()` (default false). Codex and Claude implement it; Claude answers false
  when a managed MCP config would defeat strict MCP. An unsupported engine is refused with `403
  engine_confinement_unsupported` before any thread exists.
- Threads (lane): API calls get dedicated `user` threads carrying `botId`, stamped with `thread.changed`
  (fence and `BotApiOriginStamp`); the fold only raises a fence. Confined threads get the
  no-personal-capabilities ceiling and an empty `<data_dir>/bot-api-scratch/<thread>` folder.
- Input tracking (C-Gate round 1): the API's inputs are the log's `input.accepted` lines whose
  request key starts with `bot-api:`; the stamp's `lastApiInputId` and `lastApiRunId` are informational.
- Store (lane): `bot-api.json` adds `permissionVersions` (monotonic, like `generations`) beside the
  specified fields. Key ids are UUID strings in contracts, which has no uuid dependency.
- Web (lane): the card lives in the existing per-bot folder `apps/web/src/settings/bot/BotApiCard.tsx`.
  It renders on Settings > Bots & Channels (`BotsChannelsSettingsPage.tsx`) for this machine's bots
  only; a first placement in `BotSettingsMain` (rendered only by tests) was caught while taking the
  screenshots.
- Delegation (lane): Codex and Claude confined launches by a Grok 4.7 subagent; the web card, adapter,
  fake host and client methods by a Kimi 3.1 subagent, which stopped on a provider rate limit before
  its checks; the lane finished and verified that slice. C-Gate by Astra 6.3 (high, default): round 1
  FAIL (2 P1), round 2 FAIL (1 P1), round 3 PASS (0 P0/P1).

## Active Branches/SHAs
| Branch | Owner (lane/thread) | Scope | Tip or landed SHA (date) |
|---|---|---|---|
| feat/bot-sprint-w2-b08-external-bot-api | W2-B08 | B-08 | head named in the READY report (2026-12-18) |

## Verification Proofs
The PR description lists every command and result with the head SHA it ran on. Red proofs observed
on this branch: disabling the run-start check, the delivery re-check and the MCP token guard failed
exactly the three matching host tests; reverting the blob read or the newest-input lookup failed the
long-reply and newest-input tests.

## Open Gaps
1. P2: the pending cap counts busy API threads per bot, not unsettled inputs (C-Gate finding 4).
2. P2: API threads do not carry the bot's persona or instructions (they are plain user threads with
   `botId`); confined turns use fixed confined instructions.
3. P3: "Open in terminal" on a confined thread resumes its session in the owner's own CLI (an owner
   action) without the fence.
4. P3: memory marked shareable with API callers does not exist yet; confined turns get no memory.
5. P2: two GETs that read the same new answer at the same moment can both write the informational
   stamp (the log still decides every answer); write it under the thread's write gate.
6. P3: the owner dialog keeps focus while saving (it focuses itself before the buttons disable);
   no test drives a deferred save with Tab yet.
7. NOT RUN on this VM: `@goat2/client-runtime` tests (its runner requires the pinned Node 26 and
   toolchain installs are owner-only); live Codex or Claude sessions against a real provider.
