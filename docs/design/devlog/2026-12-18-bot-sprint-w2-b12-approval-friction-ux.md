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

## Branch and commits

- Branch `feat/bot-sprint-w2-b12-approval-friction-ux`; commits listed in the PR body (head SHA in the READY report).

## Verification

Filled in from fresh runs in the lane's READY report and the PR body.

## Open items

- Mobile approval UI for `external_action` cards and chat approval: W2-B09.
- Peer connector proxy (`crates/goat2-host-ws/src/peer_mcp_proxy.rs`) keeps its existing D5 checks; tiers apply on
  the machine that owns the connector.

