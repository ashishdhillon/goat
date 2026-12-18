# Bot sprint W2-B12: approval friction (B-12)

## Goal

A person answers the one approval card they see by typing a short word ("yes", "승인", "no", "거절") instead of
tapping it, and controls connector tools per tool with four tiers (Always allow, Auto review, Ask every time, Block).
Every approval stays single-use and bound to the exact request; nothing typed in chat ever creates a standing grant.

## Baseline & audit evidence

- Base: `origin/goat2` at `7bb52514635208aff1d439c444ac1e53d0073184` (2026-12-18).
- Read from code at that base (inferred):
  - `crates/goat2-host-connectors/src/policy.rs` `StandingGrantStore::evaluate_d5_call` consumed receipts while
    deciding; the gateway (`crates/goat2-host-mcp/src/oauth/gateway.rs`) called it in its pre-dispatch loop.
  - `BotScopeEvaluator::disallowed_tools_for_engine` (`scope.rs`) has no callers, so a tool list filter has to live
    in the gateway's `tools/list` answer to reach the agent.
  - `crates/goat2-host-ports/src/control/settings.rs` `PERSON_ONLY_KEYS` has 35 keys; `is_person_only` is the
    canonical check.
  - `crates/goat2-host-core/src/core/commands/execute.rs` already derives "local person" for part 4
    (`conn_id != 0 && conn_alive && !restrict_workspace`); phone connections run with `restrict_workspace`.
- `$cxc-loop` is not installed on this VM; the lane followed Plan, Audit, Build, Check, Done by hand.

## Decisions

1. **Binding frame.** The binding rides on a new `send_chat_approval` client frame. Adding a field to
   `ClientFrame::SendInput` would have touched about 200 constructor sites in 15 crates, including
   `goat2-host-scheduler`, which this lane must not touch. The composer sends `send_chat_approval` only when its
   own word check matches and exactly one eligible card is visible; anything else stays a normal `send_input`.
2. **Binding fields** (`ChatApprovalTargetBinding`, `crates/goat2-contracts/src/card.rs`): content hash over
   `[requestId, kind, summary, context, itemId, expiresAt]`, card revision = `openedAt` ms, expiry = `expiresAt` or
   `openedAt` + 10 minutes. Client and host compute the same values; no fold or log field was added.
3. **Identity gates.** Gate 1a: `is_person_composed_input`. Gate 1b: the connection layer. The local UI socket
   (token-authenticated) maps to `LocalOwnerApp`; a phone socket must pass `PhoneSession::may_answer_chat_approval`
   (listed pairing, owner trust, `orchestration:operate`, still admitted, never a temporary web session or an
   unlisted account-verified browser). Every other caller (`Host::command` from MCP, peers, tests) is `Other` and
   refused. Messenger channels stay off (`ALLOW_CHANNEL_CHAT_APPROVAL = false`).
4. **Eligibility** (`ineligible_reason`): kind must be `approval`; computer-use app grants, phone waits, bot
   escalations (local or not, stricter than the brief), connector installs, permanent email deletion, email sends,
   high-risk one-shot actions and any token where `is_person_only` is true need a tap.
5. **Tier default.** Explicit per-tool tiers are enforced at once. The default tier for write tools without their own
   tier (`defaultWriteTier`) is off by default and set by the person in the Connectors Hub, because the mobile
   approval UI ships in W2-B09 (AGENTS.md: split features ship behind a switch). With it off, the D5 defaults apply.
6. **Receipt consumption at dispatch.** The gateway's D5 loop now uses `peek_d5_policy` and reserves receipts; all
   reserved receipts (card receipts and the caller's header receipt) are consumed in one all-or-nothing call right
   before the upstream send. Request-bound receipts are invisible to the legacy receipt paths.
7. **Auto review classifier.** Production classifier uses the host's background text-generation model through the
   same one-shot structured generation used for commit text (no thread, no acting tools, empty private folder),
   bounded to 3 s by the evaluator; untrusted or unknown run provenance escalates without calling it.
8. **Subagents.** Grok 4.7 (connectors slice) and Kimi 3.1 (web slice) were launched as briefed. Both first runs ended on
   provider rate limits (HTTP 429). Grok's partial connector work was kept and finished by the lane; Kimi's retry
   delivered the web slice, which the lane then fixed (tests, i18n, ratchets).

## Branch and commits

- Branch `feat/bot-sprint-w2-b12-approval-friction-ux`; commits listed in the PR body (head SHA in the READY report).

## Verification

Filled in from fresh runs in the lane's READY report and the PR body.

## Open items

- Mobile approval UI for `external_action` cards and chat approval: W2-B09.
- Peer connector proxy (`crates/goat2-host-ws/src/peer_mcp_proxy.rs`) keeps its existing D5 checks; tiers apply on
  the machine that owns the connector.


## C-Gate round 1 (Astra 6.3, high/default) and fixes

Round 1 at `5145541d78`: FAIL, 0 P0 / 4 P1 / 3 P2. All addressed:

- P1 gate 1a took fixed person provenance: authorship is now read from the command path
  (`crates/goat2-host-ports/src/core/chat_approval.rs` `input_provenance`: UI socket or not, inside an agent code
  cell or another machine's write or not), separate from the session gate. Test: a frame on the local UI task inside a
  remote-write scope is refused (`chat_approval_host_tests.rs`).
- P1 card receipts were keyed on the whole JSON-RPC envelope: they now bind the canonical action (tool + canonical
  arguments + policy version, `gateway_tiers.rs` `action_hash`), and a caller may name the card with
  `x-goat-approval-request` (only that card's receipt is then spent). Test: retry with a fresh RPC id and reordered
  arguments passes once; a wrong request id is held.
- P1 an auto-review escalation held an external send even after a person approved it: a matching receipt now sends
  it; a classifier block stays final (`tool_policy.rs` `decide_external_send`).
- P1 scoped approvals could commit the durable grant without the receipt: the standing grant and its receipt now land
  in one write (`add_grant_with_request_bound_receipt`), and a failed bot-allow write removes the receipt again.
  Failure-injection tests break each store file and check nothing is committed and the card stays pending.
- P2 receipts were consumed before request preparation: `Upstream::prepare` (address check, client) runs first, then
  consumption, then `dispatch`.
- P2 "always" scopes were offered on tools with an explicit tier that would keep asking: such cards offer only once.
- P2 SSE `tools/list` filtering buffered the whole stream: `SseToolListFilter` filters event by event (multi-line
  `data:` joined per the SSE format).
- GOAT 1 parity: the composer shortcut is skipped when the message carries attachments or added context, and one chat
  approval runs at a time (`requests/chatApproval.ts` `answerFromChat`).

## Ratchets

- `host-core-src-lines` (PART_HOT_W4 §4, base 91,486 of 91,495): the chat-approval logic and the auto-review classifier
  live in `goat2-host-ports` (`core/chat_approval.rs`, `core/connector_auto_review.rs`); host-core keeps the actor
  message, `Actor::chat_approve` and the command arm. The pure request-shaping half of `core/phone_wait_auth.rs`
  (`wanted`, `phone_device`, `opened_request`) moved to `goat2-host-ports` `core/phone_wait_request.rs` unchanged,
  re-exported at its old path. Result 91,397 (lowerable; the max is left for concurrent lanes).
- Web: all new UI text goes through `webT` with keys in all 9 catalogs; no file over 1,000 lines; no native `title`
  tooltip; no React Compiler bailouts.

