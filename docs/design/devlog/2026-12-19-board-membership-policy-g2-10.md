# G2-10: shared fail-closed board membership admission

## Findings

The previous MCP-only mutex did not cover peer Join/Leave, peer implicit enrolment, or the
person's WebSocket join action. The peer receiver discarded enrolment errors and authorized any
locally launched remote thread without requiring that thread's launcher to own the requested
board. The runtime could therefore create a board before the actual call failed. Dispatch records
also lacked the caller's launch-time runtime ceiling.

The implementation moves one owned membership guard and a pure join policy into
`goat2-host-ports::board::membership`. Local MCP, peer, and WebSocket entry paths take Hub write
admission before this guard. Guarded runtime methods clone the guard into blocking store closures.
Remote calls bind the authenticated peer, remote thread, and board owner before service dispatch.
Missing owner evidence or ceiling evidence refuses membership changes before board creation.
Legacy records still serve existing owner-bound members' reads and posts, while join, enrol, and
leave fail closed. New-board joins validate input knowable before creation.

Repeated dispatch correlations preserve the strictest known runtime ceiling. A missing ceiling on
either side remains missing. The shared strictest-mode helper now lives beside the existing pure
runtime-mode comparison in host-ports.

## Verification

- `cargo test -p goat2-host-ports --lib`: 403 passed, zero failed. The ceiling-direction test first
  failed and then passed after correcting the owner-mode/caller-ceiling argument order.
- `cargo test -p goat2-host-peer`: 83 passed, zero failed.
- `cargo test -p goat2-host-mcp-dispatch --lib`: 624 passed, two unrelated headless-browser tests
  failed because the desktop refused tab requests. Both failures reproduced in isolation.
- `cargo test -p goat2-host-core --lib`: 652 passed, one ignored, zero failed.
- `cargo test -p goat2-host --test board_mcp`: 13 passed, zero failed.
- `cargo test -p goat2-host --test board_mesh_hub`: 12 passed, zero failed. The focused receiving
  RPC test also passed after the ceiling-order correction.
- `cargo test -p goat2-host --test board_ws`: 9 passed, zero failed.
- `cargo clippy -p goat2-board -p goat2-host-peer -p goat2-host-ports -p goat2-host-core
  -p goat2-host-mcp-dispatch -p goat2-host-ws -p goat2-host --all-targets -- -D warnings`: passed.
- Rustfmt checks for every touched crate and `git diff --check`: passed.
- `python3 scripts/check-layers.py --manifests`: 74 crates, zero layer violations.
- `pnpm check:ratchets`: passed. `host-core-src-lines` is 91,480 against 91,495.
- `cargo check -p goat2-host-bot --tests`: failed only because the out-of-scope
  `bot/auto_hub/board_wake_tests.rs` fixture lacks the new required `caller_runtime_ceiling` field.
  A one-line fixture exception was requested but not granted during this turn.

NOT RUN: the complete workspace check, because the out-of-scope auto-hub fixture does not compile.
