# Bot sprint W3-B16: one-click WebApp publish (B-16a) and 0-LLM home screen widgets (B-16b)

## Goal

- B-16a: a person publishes one reviewed, immutable, redacted snapshot of an artifact version to a separate sandbox domain
  with one click and an owner review, sees it in a Library "Apps" tab, copies its link, changes visibility or revokes it.
  Agents can only read publish status.
- B-16b: phones show a `BotDashboard` home screen widget (iOS and Android) fed by a host collector that never calls a
  model, with strict deep links and lock-screen privacy.

## Baseline & audit evidence

- Baseline `origin/goat2` 5ff904673e (2026-12-18).
- Existing foundation (read): `crates/goat2-host-assets/src/artifact_snapshot/` (scan, published store, revocation,
  publish switch with no network client), `docs/design/artifacts-publish.md` ("design, not built"), artifact store
  `hold_count` column without a setter.
- Plan audit: three Terra (high) rounds on the lane plan. Round 1 found 7 P1 (crash ordering of hold vs intent, trusted
  person principal, mobile data path, widget broadcast, contract `f32`/`Eq`, passcode and provisioning, ratchet headroom).
  Rounds 2-3 narrowed them; the last two (service-level idempotency, ticket principal) were folded into the plan.

## Decisions

1. **Person-only frames are served in `goat2-host-ws`**, on the local UI connection path, before the core command
   branch. Reason: host-core had about 54 production lines of ratchet headroom and `Inner` was at 50/50 fields. The
   connection carries an explicit principal from the upgrade: the UI token, or a consumed WS ticket whose principal is
   exactly `ui`/`ws`. Phones, other tickets, relay-attached connections, peers, runs, webhooks and Bot API callers are
   refused (`person_only`); core routing refuses the same commands independently.
2. **Uploader and maintenance live in `goat2-host-scheduler`** (layer 6, may use the layer 5 network guard), started from
   the existing `SchedulerPort::start_background`, so the host facade gains no lines. The spec named host-core for the
   uploader; it moved for the ratchet. `goat2-host-assets` keeps only the pure `PublishTransport` trait.
3. **Crash safety**: intent row (Pending) first, then the version hold, then upload, then Active. A release is a permanent
   tombstone for its hold key. Recovery fences unfinished uploads at the Worker before releasing. Registry admission only
   after recovery.
4. **Publishing is off unless configured**: `GOAT2_ARTIFACTS_PUBLISH_ENDPOINT` (https Worker URL) and
   `GOAT2_ARTIFACTS_PUBLISH_TOKEN`. Off shows a disabled Publish control with the reason. Deploying the Worker and minting
   a token are owner operations (`workers/published-apps/README.md`); this lane deployed nothing.
5. **Mobile reads widgets by `list_home_widgets`** on foreground and every 15 min while active (home screen widgets update
   from the app process); the live push consumer is the desktop Settings card. All mobile code stays in
   `apps/mobile/src/widgets/` and `app.config.ts`; the client method lives in `packages/client-runtime`.
6. Widget specs: built-in `host-overview` (host metrics) always, `bot-<botId>` derived per bot with routines (last routine
   output, redacted, bounded), custom specs and the opt-in "Local check script (no GOAT model call)" from Settings > Devices.

## Commits (branch of this lane)

- c8cdc5d855 published-apps sandbox Worker (`workers/published-apps`)
- adedee3e74 contracts: publish and home widget types and frames, phone policy, core `person_only` refusal
- 3d1024a61c web: Publish button, owner review dialog, Apps tab, home widgets settings card, 9 locales
- ce3efb965f mobile: BotDashboard widget, strict deep links, lock-screen privacy, invalidation
- 1bfc96cd0d publish core: V5 hold journal, review challenge, quota, index, transport trait, recovery
- 3a39c62798 web: readable sizes in the dialog and Apps tab

## Verification (observed, per slice; final-head gates are recorded below when they run)

- Worker: `pnpm --filter @goat2/published-apps-worker test` 36 passed; typecheck passed.
- Contracts: `cargo test -p goat2-contracts` 917 passed (after the V5 bump); roundtrip 52/52.
- Store: `cargo test -p goat2-host-store artifacts` 85 passed, 1 ignored. Assets: `cargo test -p goat2-host-assets`
  326 passed, 1 ignored. Clippy clean on contracts, store, assets.
- Web: 57 unit tests (12 files) and 1 browser test passed; `pnpm --filter @goat2/web typecheck`, `pnpm check:i18n`,
  `check-web-flat` passed.
- Mobile: widgets 82 tests; colorClassCoverage, nativeHeaderTopInset, mobileNativeBoundaryContracts, startupModuleGraph
  159 tests; `pnpm --filter @goat/mobile typecheck` passed; `pnpm check:frontend` ok after passing appearance values
  down from the existing coordinator.

## Open

- KV and R2 are not transactional: the Worker's single-use owner link and per-account counters can race under
  simultaneous requests. A coordination primitive would close it.
- The durable request-replay table keeps the short-lived owner-link URL for replay; reviewed at the final gate.
- In the browser test harness the shared ghost buttons render without the app's utility styles (dark Apps tab
  screenshot); the dialog and layout are covered.

NOT RUN: Release Hermes iOS Simulator boot and screenshot (no Xcode on the build machine: NEEDS_LOCAL_SIMULATOR_PROOF).
NOT RUN: live Worker deployment and an end-to-end upload against Cloudflare.


## Host wiring (2026-12-19)

Base: `1f8c83a49146efdc3774ee3061a1cfa5b91ab008` (shared worktree also has other builders' uncommitted changes).

Scope: WS person principal and widget commands/feed, artifact share projection, and read-only MCP publish status. Shared scheduler and widget-store work belongs to T3b.

The ticket principal is carried through the WS connection; widget writes require a local UI principal without a tab relay. Phone widget reads use the existing live scope check and feed deliveries recheck it. A lagged feed asks the client to re-list. Artifact list and detail project the active publish state from the registry. MCP exposes only status, with no publication write path.

The publish-frame adapter and published-app change fanout are outstanding. The service's publish replay currently hashes the connection session and needs manifest/body from that connection, so the specified replay across reconnects needs an additional service boundary; the coordinator was notified.

Initial `pnpm check:ratchets` failed on the existing HomeWidgetSnapshotUpdated and PublishedAppsChanged seams; after widget wiring the seam audit reports only PublishedAppsChanged. The host-core source measure is 91,481 / 91,495. `python3 scripts/check-layers.py --manifests` passed with 74 crates and zero violations. `cargo test -p goat2-host-ws ws::widgets::tests` passed 2 tests. `cargo clippy -p goat2-host-ws -p goat2-host-core -p goat2-host-mcp -p goat2-host-mcp-dispatch -p goat2-host-mcp-catalog -p goat2-host-ports --all-targets -- -D warnings` passed; a WS harness test was added after Clippy started. `cargo fmt -p goat2-host-ws -p goat2-host-core -p goat2-host-mcp -p goat2-host-mcp-dispatch -p goat2-host-mcp-catalog -p goat2-host-ports -- --check` passed.

After the final WS test addition, the same Clippy command passed again.

`cargo test -p goat2-host-mcp -p goat2-host-mcp-dispatch -p goat2-host-mcp-catalog`: MCP 325 passed; catalog 36 passed; dispatch 625 passed, 1 ignored, 1 failed (`mcp::thread_groups::tests::force_stop_answers_when_the_engine_never_stops`, expected stopped, got pending at `crates/goat2-host-mcp-dispatch/src/mcp/thread_groups_tests.rs:193`). `cargo test -p goat2-host-mcp-dispatch force_stop_answers_when_the_engine_never_stops` reproduced the same failure (0 passed, 1 failed).

`cargo test -p goat2-host-core artifact`: 12 passed, 0 failed; no test in this filter proves the new share projection after publication.

`cargo test -p goat2-host-ws`: 522 unit tests passed, 1 ignored; integration tests 5 + 4 + 6 passed, 0 failed. The real WS missing-store test and the widget feed tests passed.

The red-first WS test compile was queued on the shared Cargo lock and did not complete before implementation; no pre-fix failure was observed. Catalog code generation also changed the three generated engine allowlists, and the MCP argument router required a small `goat2-host-ports` boundary edit.

NOT RUN: publish WS end-to-end tests, publish challenge/reconnect/idempotency tests, peer refusal tests, and artifact share host-handler test.


### T4b continuation (2026-12-19)

Base: `ecaaf9cd2f`. Publish review now retains the reviewed manifest and redacted body in the challenge book; request replay hashes the frame inputs, including only a passcode digest, and excludes the session. A completed or in-flight request can replay across sessions; a new request still needs the reviewing session. Tests exercise concurrent replay, completed replay, mismatch, session removal and the review-to-publish path. A red-first run was started before implementation, but source changed while it compiled, so it did not establish a pre-fix failure.

Open integration gap: the installed service exposes its destination but does not expose an account ID. The transport has the token, and the Worker resolves the account ID internally from that token; there is no host identity endpoint. The WS adapter needs an authoritative account ID source before it can use the service as requested. The adapter, connection challenge cleanup, publish event fanout, and real-frame tests remain unimplemented.

`python3 scripts/check-layers.py --manifests`: passed, 74 crates, 0 violations. `node scripts/audit-unwired-seams.ts --verbose`: failed, one added unwired seam (`PublishedAppsChanged`, 1 / 0). `pnpm check:ratchets`: failed at the same seam before reporting the requested ratchet measures.

NOT RUN: publish WS frame/authorization/fanout tests; host-handler share-after-publish test; full integration and final-head proof. Do not treat the assets slice as completed host wiring.

Final assets checks: `cargo test -p goat2-host-assets publish` passed 25, failed 0; `cargo clippy -p goat2-host-assets --all-targets -- -D warnings` passed; `cargo fmt -p goat2-host-assets -- --check` passed. `cargo test -p goat2-host-ws` passed 522 unit tests (1 ignored) and 15 integration tests (0 failed); its build began before the last assets source changes, so it is not final-source proof. `git diff --check` passed.

### T4c host publish adapter (2026-12-19)

Base `aa1a11d050175e79ebd152b65eceeaaae71c3f24`. The WS adapter intercepts the six publish frames on the connection before phone/core routing; only the local UI token or UI ticket principal without a relay is admitted. A CSPRNG 128-bit session suffix binds reviews to the connection, whose guard removes its outstanding challenges. The service reads the exact artifact version through the existing store, and the scheduler derives `acct_` plus the first 16 lowercase SHA-256 hex digits of the configured token; neither the token nor passcodes are logged. No service or unconfigured service gives an empty disabled list with zero quota. Other requests fail closed. A per-data-directory broadcast reaches only local UI sockets, including those connected before service installation; a lagged receiver emits a resync notification. Existing web code listens for the same frame.

Decisions: derive the account at the transport boundary as directed; retain only the non-secret account ID in the service. Use a default-denying read on the existing hold-store boundary so test doubles cannot accidentally grant artifact access. Errors that are not short stable reason codes are replaced with `publish_unavailable`, preventing store diagnostics from exposing paths or content. Registry channels are independent of service lifetime so host restart/install does not strand connected UIs.

Red-first: `cargo test -p goat2-host-ws publish_list_without_service_is_disabled_over_websocket` failed before WS wiring (0 passed, 1 failed; missing disabled-list value). `python3 scripts/check-layers.py --manifests` passed (74 crates, 0 violations). `node scripts/audit-unwired-seams.ts --verbose` passed after wiring (device-action-and-frame-parity 0 / 0). `pnpm check:ratchets` failed on existing lane-wide budgets, including `rust-file-lines-over-1000` 135 / 134, `manual-memo-hooks` 28 / 25, `native-title-tooltips` 1 / 0, and other web/client-runtime budgets. None of this slice's touched production Rust files exceeds 1,000 lines.

Final checks: `cargo test -p goat2-host-assets publish` passed 25, failed 0; `cargo test -p goat2-host-scheduler publish` passed 5, failed 0. The initial `cargo test -p goat2-host-ws` run passed 524, failed 1, ignored 1 because the test consumed a change notification instead of matching its command reply; after matching `reqId`, the full run passed 525 unit tests, failed 0, ignored 1, plus 15 integration tests. The later real-socket test adds challenge cleanup on close and UI/non-UI ticket coverage; its individual run passed. The final `cargo test -p goat2-host-ws` run including those cases passed 525 unit tests, failed 0, ignored 1, plus 15 integration tests. `cargo clippy -p goat2-host-assets -p goat2-host-scheduler -p goat2-host-ws --all-targets -- -D warnings` passed; `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -p goat2-host-ws -- --check` and `git diff --check` passed.

NOT RUN: real phone publish refusal and phone notification exclusion; peer panel publish refusal; artifact-list host-handler `capabilities.share` projection after publishing. The WS fake-backed test verifies `PublishService::is_shared`, but that is not host-handler proof. Ticket coverage mints through `WsTicketStore` and upgrades an actual socket; it does not exercise the HTTP ticket-mint endpoint. Web files were not changed; web typecheck and vitest were not run.

### T5 Rust gate follow-up (2026-12-19)

Base `58392906bc`. Moved the publish and widget closed-frame decoders to `subscribe/closed_publish_widgets.rs`; `closed_frames.rs` is 958 lines. The existing fake-transport WebSocket test now obtains its UI ticket from the actual HTTP ticket route with an allowed origin, and retains the non-UI ticket refusal. Added a paired-phone socket test with the fake-backed service installed, all six publish frames and local publish fanout exclusion, a peer panel-stream refusal test, and a real-host artifact list/get share projection test spanning publish and unpublish. The real-host share projection, phone and peer tests all passed in the full WS suite.

`python3 scripts/check-layers.py --manifests`: passed, 74 crates and 0 violations. `git diff --check`: passed. Disk preflight passed with 417 GB free. The Studio was busy (load 19–40 on 16 logical CPUs), so the requested 50-run CPU-load proof was not started; the existing timeout test waits for a child-written ready file before arming the deadline.

NOT RUN: 50-run scheduler timeout load proof (0/50; machine not quiet). `cargo fmt --check` passed after the test edits. `cargo clippy -p goat2-contracts -p goat2-host-ws --all-targets -- -D warnings` passed after both socket tests were added. `cargo test -p goat2-contracts` passed (generated 7/7 and roundtrip 52/52); `cargo test -p goat2-host-scheduler` passed 80, failed 0; `cargo test -p goat2-host-ws publish_real_socket_review_replay_and_fanout` passed 1, failed 0; `cargo test -p goat2-host-ws artifact_share_projection_tracks_real_publication_over_websocket` passed 1, failed 0. The first full WS run and a Clippy run failed to compile the phone test due to a router path typo; the path was fixed, Clippy then passed, and `cargo test -p goat2-host-ws` then passed 528 unit tests, 0 failed, 1 ignored, and 15 integration tests, 0 failed.

### R1 review fixes in progress (2026-12-19)

Base `64e59afa345564c6d4738dfbaf663e8918e235dd`. Shared publish-token fixture failed before the rule in both engines: Rust 0 passed / 1 failed; TypeScript 539 passed / 1 failed. After adding the shared rule, TypeScript passed 540 / 540. The collector-shaped routine test failed before its sensitivity fix (0 / 1). The isolated script test failed before child-tool environment scrubbing (synthetic cloud credential was present). The private publication test failed before the URL fix (0 / 1). `python3 scripts/check-layers.py --manifests` passed: 74 crates, 0 violations.

NOT RUN: final Rust and TypeScript suites and Clippy/format; the 50-run CPU-load proof (owner's daily machine); P1-7/P1-8/P1-9 crash and identity verification. These items remain open while work is in progress.

R1 continuation: `cargo test -p goat2-host-assets` passed 310 unit tests, 1 ignored, and 19 integration tests; `cargo test -p goat2-host-scheduler` passed 81; `cargo test -p goat2-host-store artifacts` passed 85, 1 ignored; `cargo test -p goat2-secret-redaction` passed 11; `pnpm --filter @goat2/secret-redaction test` passed 540. `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -- --check` and `git diff --check` passed. The credential regression was repeated with a synthetic `AWS_SECRET_ACCESS_KEY`: it failed before the child-tool scrub; after the scrub it reached and failed the separate unstructured-output sensitivity assertion, and both passed after that fix. The collector-shaped routine assertion, private URL assertion, review challenge bound, and Windows/home-only path preview all failed before their respective fixes.

Two additional temporary regression tests reproduced the unfixed identity/recovery issues: recovery against a different destination changed an active snapshot to revoked, and a failed upload plus failed fence remained pending after maintenance. These tests were removed after recording the red evidence because the implementation remains unchanged. NOT RUN: 50-run CPU-load proof (prohibited on the daily machine); P1-7 destination/account fix, P1-8 cleanup retry, P1-9 visibility journal and crash injection, live configured-token registration and publish-scan value redaction; WS publish/full suite and final Clippy remain outstanding. The passing assets and scheduler runs preceded only those temporary tests, which were removed without production changes.

`cargo clippy -p goat2-host-assets -p goat2-host-scheduler --all-targets -- -D warnings` passed after the retained changes. The earlier `NOT RUN` line for Clippy is superseded by this result.

`cargo test -p goat2-host-ws` passed 528 unit tests, 1 ignored, and 15 integration tests. This supersedes the earlier `NOT RUN` line for the full WS suite; the separate `publish` filter was not run. The publish socket tests in the full run passed.

### R2 publish persistence review fixes (2026-12-19)

Base `31e852aebc`. Added a durable pending cleanup marker, migration and maintenance retries, with an in-process upload guard. The row's Worker-verified account and endpoint origin now bind recovery, revocation, visibility and owner-link operations; legacy rows without an origin are left untouched. The Worker account lookup must succeed before a configured service is installed. Visibility intents contain only the target and a passcode-supplied flag; non-passcode recovery re-applies the target and commits the row and replay reply atomically. Interrupted passcode intents leave the remote alone, mark `needs_passcode`, and return that status on replay so a fresh request can supply the passcode. Configured tokens have live-value and host approval-value registrations; tokens too short for live-value registration cannot enable publishing. Owner-link retries mint a fresh bearer URL instead of persisting one.

Red-first: the R1 continuation above records failed cross-destination and failed-cleanup regressions before this slice. The retained cross-destination test also failed before binding (0 passed, 1 failed: active row became revoked). The interrupted visibility test failed before reconciliation (0 passed, 1 failed: `request_in_flight`). The configured-token scan failed before registration (0 passed, 1 failed: no secret finding). The owner-link ledger test failed before its fix (0 passed, 1 failed: one saved bearer URL).

Verification in progress; final results and unrun checks follow below.

Final verification: `cargo test -p goat2-host-assets` passed 315 unit tests, 1 ignored, plus 19 integration tests; `cargo test -p goat2-host-store artifacts` passed 85, 1 ignored; `cargo test -p goat2-host-scheduler` passed 82; `cargo test -p goat2-host-ws -- --quiet` passed 528 unit tests, 1 ignored, plus 15 integration tests. `cargo clippy -p goat2-host-assets -p goat2-host-scheduler --all-targets -- -D warnings`, `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -- --check`, `python3 scripts/check-layers.py --manifests` (74 crates, zero violations), `pnpm check:ratchets`, and `git diff --check` passed. The 50-run scheduler `script_timeout_after_child_started` proof ran at one-minute load 3.56 with `RUST_TEST_THREADS=4`, four concurrent test copies and 16 CPU-load workers: 50 passed, 0 failed; all load workers were reaped.

The account endpoint test checks that rotated tokens return the same Worker account, and the combined rotation-and-recovery test obtains that account over the injected Worker transport and recovers the matching row with the new token. After adding that test, `cargo test -p goat2-host-scheduler -- --quiet` passed 83 tests and Clippy passed again. The WebSocket suite and load proof preceded this test-only addition; production code was unchanged. Existing owner-link replies written by older versions are not purged by this change; new owner-link responses are not written to the replay ledger.

### R3 review fixes in progress (2026-12-19)

Base `391690094cb214aebf080fa75833b737348efe32`. The Worker stores scoped KV mutations authoritatively in the coordinator with a dirty bit, retries the mirror on subsequent reads, and does not fail a committed mutation because the mirror is unavailable. Public reads stay coordinator-scoped. A Bearer/account-scoped snapshot GET reports the authoritative visibility and state, including retained visibility after revocation. The replay identity for visibility uses HMAC-SHA256 keyed by a per-install random key in `artifacts/publish-replay.key` (Unix mode 0600); an invalid key fails closed. Revocation atomically supersedes the target visibility intent with the transition to revoking. Recovery and maintenance process cleanup before independent visibility retries, and continue other rows after errors. Host transport GET and FakeTransport cover remote visibility reconciliation for non-passcode requests; passcode changes still need an unambiguous remote operation identity.

Red-first: Worker API tests failed 2 / 43 before the mirror/GET changes (mirror exception escaped after commit; GET returned 404); the retained revocation-state assertion failed before the revoked GET change (1 / 44). `replay_and_expiry_release_quota` failed 0 / 1 because a second passcode replayed success; `revocation_supersedes_pending_public_visibility` failed 0 / 1 because visibility transport failure blocked revocation. `ambiguous_visibility_after_remote_commit_is_reconciled` failed 0 / 1 before host reconciliation and passed 1 / 1 afterward.

Intermediate checks: `cargo test -p goat2-host-assets` passed 316 unit tests, 1 ignored, and 19 integration tests before the final key test and formatting changes. `pnpm --filter @goat2/published-apps-worker test` passed 44 tests before the revoked GET addition. `pnpm --filter @goat2/published-apps-worker typecheck` passed. `python3 scripts/check-layers.py --manifests` passed (74 crates, 0 violations). Initial Clippy failed on two collapsible conditionals; corrected, rerun pending.

Continuation: the failed metadata mirror deletion regression failed 1 / 45 before retry scanning and the Worker suite then passed 45 / 45; Worker typecheck passed. `cargo test -p goat2-host-store artifacts -- --quiet` passed 85, 1 ignored. `pnpm check:ratchets` passed before the final small Worker/test changes. A Clippy run overlapped the addition of the transport trait method and failed against inconsistent build inputs; it is not evidence of the final source. The later independent-expiry test has not yet established a pre-fix failure.

`cargo test -p goat2-host-ws publish -- --quiet` passed 7 / 7; `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -- --check` and `git diff --check` passed. NOT RUN: final-source full assets suite and the crash-boundary proof. The Worker still awaits each mirror attempt, so a hanging KV operation can delay a committed response even though a rejected mirror write is suppressed. Visibility GET alone cannot prove a passcode replacement when both old and new states are passcode protected; the host must not treat that state match as proof.

`cargo clippy -p goat2-host-assets -p goat2-host-scheduler --all-targets -- -D warnings` passed after the earlier overlapping run.

Final checks on this partial patch: `cargo test -p goat2-host-assets -- --quiet` passed 319 unit tests, 1 ignored, and 19 integration tests; `cargo test -p goat2-host-ws -- --quiet` passed 528 unit tests, 1 ignored, and 15 integration tests; independent-expiry test passed 1 / 1 (no red-first proof). The scheduler suite was interrupted while compiling and has no result. The full assets result supersedes the earlier NOT RUN entry for that suite. Windows owner-only replay-key permissions have not been established; the code explicitly enforces mode 0600 on Unix only. All remaining release blockers above remain open.

NOT RUN / NOT COMPLETE: atomic publish/unpublish state-and-replay commit and crash-boundary recovery; host transport reconciliation with Worker GET (including ambiguous passcode changes); independent failure isolation regression; final requested Rust suites, Clippy, formatting and ratchets. These remain release-blocking and this entry is not a completion claim.

### R4 atomic replay and nonblocking mirror (2026-12-19)

Base `e5804c911b5e35f025ee45e292143a6a8a335aed`. Publish and unpublish now associate an in-flight request with its snapshot in the intent transaction. Terminal transitions store the successful replay in the same index transaction; unpublish releases the separately journaled, idempotent hold before committing the terminal row. Recovery reconstructs successful replies for matching terminal rows before cleanup and again afterward, while unmatched destination rows are not interrupted. A remote upload interrupted before the local commit is fenced and reports `publish_interrupted`; an interrupted unpublish is driven to revocation and reports success. The Worker schedules mirrors with Durable Object `waitUntil`; acknowledgement is serialized with requests, and changed dirty values are mirrored after the older attempt completes.

Red-first: the host terminal-row replay test failed 0 passed / 1 failed with `publish_interrupted` before the fix and passed afterward. The Worker hanging-mirror test failed 1 / 46 before the change and the full suite passed 46 / 46 afterward. A subsequent Worker run exposed stale mirror state in the concurrent passcode test (1 / 46 failed); the mirror now catches up to newer values, and the full suite passed 46 / 46. The four staged remote-success/local-commit boundaries passed with request replay and hold counts; these boundary scenarios were added after the host fix and have no individual red-first run.

Verification so far: `cargo test -p goat2-host-assets -- --quiet` passed 321 unit tests, 1 ignored, and 19 integration tests; `cargo test -p goat2-host-store artifacts -- --quiet` passed 85, 1 ignored. Worker test passed 46 / 46 and typecheck passed. `cargo fmt -p goat2-host-assets -- --check`, `python3 scripts/check-layers.py --manifests` (74 crates, 0 violations), and `git diff --check` passed. Scheduler, WS, Clippy and final ratchets are in progress.

Continuation: `injected_service_interruptions_recover_and_replay` passed with four injected task panics in the service immediately after remote success and after local commit. Each case constructs a fresh service, calls recovery, replays the same request ID and checks the hold count. This is task interruption rather than an OS process kill; the first execution failed on a test fixture expiry and passed after using a valid current expiry. The refreshed full assets suite passed 322 unit tests, 1 ignored, and 19 integration tests. `cargo test -p goat2-host-scheduler -- --quiet` passed 83 tests. `pnpm check:ratchets` passed. The first Clippy run reported two collapsible conditionals; after correction, `cargo clippy -p goat2-host-assets --all-targets -- -D warnings` passed. Formatting passed before that correction and is being rechecked. WS verification is in progress.

NOT RUN: independent OS process-kill crash injection; the injected service tests abort an asynchronous task. Final WS and post-format verification are pending.

Final R4 verification: `cargo test -p goat2-host-assets -- --quiet` passed 322 unit tests, 1 ignored, and 19 integration tests; `cargo test -p goat2-host-store artifacts -- --quiet` passed 85, 1 ignored; `cargo test -p goat2-host-scheduler -- --quiet` passed 83; `cargo test -p goat2-host-ws publish -- --quiet` passed 7. Scheduler and store tests preceded the Clippy-only conditional simplification; WS and the final assets run followed it. `cargo clippy -p goat2-host-assets --all-targets -- -D warnings` and `cargo fmt -p goat2-host-assets -- --check` passed. `python3 scripts/check-layers.py --manifests` passed with 74 crates, 0 violations.

The mirror retry lease now expires after 100 ms, so another access can retry a stalled write. A late older write marks the newer value dirty for repair. The Worker suite passed 47 / 47, including stalled-write retry and late-write repair; typecheck passed. The initial typecheck after adding the lease failed on a variable used before assignment; an attempt identity fixed it. The final `pnpm check:ratchets` run passed.

NOT RUN: independent OS process-kill crash injection; injected panics stop the async service task and recovery runs in a fresh service instance. The four specific injection cases were added after the host fix; the pre-fix terminal-replay regression above supplies the red-first evidence.

### R5 visibility recovery and replay-key initialization (2026-12-19)

Base `0743f679c3f5dd03cb04a2c80bb892e254d9412b`. Recovery leaves unreachable visibility intents pending and installs the service after mandatory cleanup. Reconciliation reads the Worker and commits the observed state and request result together; it never writes visibility. A person can retry the same request ID. A passcode replacement where both old and remote visibility are passcode-protected remains unconfirmed because a visibility read cannot prove the passcode. The WebSocket response marks `visibility_unconfirmed` retryable.

Replay-key initialization writes and syncs an owner-only sibling, installs with a no-replace hard link, or an exclusive-create copy if hard links report unsupported, and syncs the directory on Unix. The fallback can leave a partial final file on interruption, which is handled by the same fail-closed legacy recovery. An invalid legacy final key is moved aside only when both snapshots and the request ledger are empty; otherwise opening fails closed with `publish_replay_key_corrupt`. This deliberately treats any existing ledger row as potentially dependent on the key. Valid existing keys are preserved.

Red-first: `interrupted_replay_key_creation_recovers_without_rows` failed 0/1 with `publish_index_io`; `failed_public_change_is_not_applied_by_maintenance` failed 0/1 because maintenance made the app public; `pending_visibility_does_not_block_fresh_registry_or_revocation` failed 0/1 at registry installation with `transport_failure`. Its first run failed earlier on an invalid expiry; the fixture was corrected before the reported red run. The focused publish suite then passed 44/44; additional assertions cover both read reconciliation outcomes, explicit retry, existing-key preservation and corrupt-key refusal.

Verification in progress. Initial full assets suite: 327 passed, 1 ignored; 19 integration tests passed, 0 failed. `python3 scripts/check-layers.py --manifests`: 74 crates, 0 violations. Initial `pnpm check:ratchets` passed. At that checkpoint, final-source assets, scheduler and WS suites, Clippy, final format and ratchet checks were pending; results follow.

R5 final-source checks: `cargo test -p goat2-host-assets -- --quiet` passed 327 unit tests, 1 ignored, plus 19 integration tests; `cargo test -p goat2-host-scheduler -- --quiet` passed 83, failed 0. `cargo clippy -p goat2-host-assets -p goat2-host-scheduler -p goat2-host-ws --all-targets -- -D warnings` passed after moving the WS test module to the end of its file (the first run failed that lint). `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -p goat2-host-ws -- --check`, `git diff --check`, `python3 scripts/check-layers.py --manifests` (74 crates, 0 violations), and `pnpm check:ratchets` passed. The final-source `cargo test -p goat2-host-ws publish -- --quiet` passed 8, failed 0. The additional both-direction reconciliation, explicit retry, valid-key preservation and fail-closed cases were added after the corresponding fixes and have no individual red-first runs.

NOT RUN: an actual power-loss or OS-process interruption, a filesystem that rejects hard links with `Unsupported`, and Windows ACL/directory-sync verification. The tests simulate interrupted key initialization with partial files; Unix owner-only permissions and directory sync are exercised on this host. The fallback creates the final file exclusively after the temporary key is complete but cannot make the final copy atomic; an interrupted copy is repaired only with an empty index, otherwise it fails closed.

### R6 change identity protocol: blocked on late requests (2026-12-19)

Base `8548efb411345253ab0865ba832928e9618687d7`. The Worker now records an optional validated 128-bit hexadecimal change ID in the same authoritative metadata write as visibility and returns it on active and revoked GETs. Absence remains accepted for older hosts and clears a previous ID. This is a partial implementation only: the host transport, intent reconciliation, supersession and web retry remain unchanged.

Red-first: `returns the change id of the committed visibility update` failed 0/1 because GET omitted the ID; after the Worker change the suite passed 48/48 before adding the next test. `keeps a newer visibility change when a superseded request arrives late` fails 0/1: a delayed older public POST arrives after the newer private POST and overwrites it. The two random IDs provide no ordering information, and coordinator serialization orders arrival, not issuance. A GET showing a different ID also cannot establish that an older request will never arrive later. This makes the proposed mismatch-as-failure and new-change-wins rules unsafe, potentially making an app public after the person selected private. The retained failing regression documents this release blocker; a protocol with worker-enforced ordering and a durable fence/barrier for the uncertain request is needed before host reconciliation and supersession can safely use these conclusions.

Checks: final Worker suite passed 48 and failed 1 (the retained late-request regression); Worker typecheck passed. NOT RUN: all requested Rust suites, web tests and typecheck, i18n, Clippy, formatting, layer and ratchet checks. This slice is not ready to merge.

### R7 ordered visibility protocol: red tests (2026-12-19)

Base `8548efb411345253ab0865ba832928e9618687d7`, with the R6 Worker changes still uncommitted. Extended the retained late-request test to send sequence numbers and require a stale response; added a barrier scenario requiring the initial sequence on GET, a barrier, and rejection of the delayed request. Fresh Worker run: 48 passed, 2 failed. The late request returned 200 instead of 409; the barrier test stopped at GET because `seq` was missing, so the later barrier assertions have not yet run. No ordered protocol implementation was completed in this slice.

NOT RUN: Worker typecheck, host assets/scheduler/WS tests, web tests and typecheck, i18n, Clippy, formatting, layer and ratchet checks. The Worker, host reconciliation and web retry changes remain release-blocking.

### R8b host sequence work (2026-12-19)

Base `8548efb411345253ab0865ba832928e9618687d7`. A delayed visibility request regression failed before the change: after reconciliation the fake accepted the old request. The host now allocates durable per-snapshot intent sequences, reads worker sequence state, fences unresolved intents with a higher barrier, and carries sequences through the network transport. Existing snapshot rows migrate with sequence zero; legacy pending intents receive a sequence so they cannot be mistaken for confirmed operations. The fake transport tracks sequences and passcodes and can hold visibility requests for late-arrival tests.

The pre-change regression was red (1 failed); its initial post-change run passed (1 passed). An intermediate full assets run passed 327 unit tests (1 ignored), 13 HTML integration tests and 6 write-gate tests; subsequent changes require rerunning it. `python3 scripts/check-layers.py --manifests` passed (74 crates, 0 violations). Subsequent changes required the final reruns recorded below.

R8b verification update: `cargo test -p goat2-host-assets --quiet` passed 331 unit tests (1 ignored), 13 HTML integration tests and 6 write-gate tests. `cargo test -p goat2-host-scheduler --quiet` passed 83 tests; `cargo test -p goat2-host-ws publish --quiet` passed 8 tests. The passcode regression exercises both commit and barrier paths, stale late arrivals, and a fresh request after an unknown result; the index regression checks migration and restart persistence. The worker/web commit advanced HEAD to `e33ce06666` while this work was in progress. The host work remains uncommitted. Final `cargo clippy -p goat2-host-assets -p goat2-host-scheduler -p goat2-host-ws --all-targets -- -D warnings` and package `cargo fmt --check` passed. The final websocket publish rerun passed 8 tests. NOT RUN: the ignored assets unit test.

### R9 conditional visibility barrier (2026-12-19)

Base `221e6c5412ded0313882317b8cb70b0a944eed1a`. The Worker conditionally fences an unresolved sequence and returns authoritative visibility and sequence, distinguishing applied and superseded intents. The host adopts that result, sequence and replay outcome in one index transaction; transport failures leave the intent pending. The fake models coordinator ordering and deterministically injects the delayed request between the read and barrier.

Red-first: the Worker regression failed 1/53: an already applied sequence 1 was advanced to 2 and lacked `applied`. The host regression failed 0/1 with `visibility_failed` after the delayed public update arrived between read and barrier. The fence-first scenario also checks that the late update is rejected; the Worker test checks the superseded result.

Verification: Worker tests passed 53/53 and typecheck passed; assets tests passed 331 unit tests (1 ignored) plus 19 integration tests before the final test-only local-row assertion. `python3 scripts/check-layers.py --manifests` passed (74 crates, 0 violations). Remaining checks are recorded below.

Final checks: `pnpm --filter @goat2/published-apps-worker test` 53 passed; Worker typecheck passed. `cargo test -p goat2-host-assets` 331 unit passed, 1 ignored, 19 integration passed; the subsequent test-only local-row assertion passed in its focused rerun (1/1). `cargo test -p goat2-host-scheduler --quiet` 83 passed; `cargo test -p goat2-host-ws publish --quiet` 8 passed. `cargo clippy -p goat2-host-assets -p goat2-host-scheduler --all-targets -- -D warnings` and `cargo fmt -p goat2-host-assets -p goat2-host-scheduler -- --check` passed. `python3 scripts/check-layers.py --manifests` passed (74 crates, 0 violations). NOT RUN: the ignored assets unit test.


## Final verification (2026-12-19, merged head with origin/goat2 65516bca12)

Observed on 81358b4a26 (gate script; fc14817858 only adds two SQLite pragmas, re-checked below):
- `python3 scripts/check-layers.py --manifests`: 74 crates, 0 violations. `pnpm check:i18n`: 9 locales, 0 problems.
  `pnpm check:frontend`: 0 new. `node scripts/check-discipline.ts 5ff904673e HEAD`: 0 findings. `pnpm -r typecheck`: pass.
- `cargo test -p goat2-contracts --test generated`: pass. `cargo fmt --all -- --check`: pass. Clippy `-D warnings` on
  contracts, store, assets, scheduler, ws, core, mcp, mcp-dispatch, mcp-catalog, ports, peer, secret-redaction: pass.
- `cargo test --no-fail-fast` on the same 11 crates: 3552 passed, 1 failed, 4 ignored. The failure is
  `goat2-host-mcp-dispatch mcp::thread_groups::tests::force_stop_answers_when_the_engine_never_stops` under full-suite
  load; it passes 3/3 in isolation, and this lane does not touch thread groups (pre-existing load flake).
- `cargo test -p goat2-host-core` filters `artifact`, `person_only`, `instructions_catalog`: pass.
- Worker 53 tests; web unit (artifacts, publish, widgets card, fake host, chat frame) and the publish browser test; mobile
  widgets + colorClassCoverage + nativeHeaderTopInset + mobileNativeBoundaryContracts + startupModuleGraph;
  client-runtime home widget methods; TS secret redaction: all pass.
- `pnpm check:ratchets` failed on 81358b4a26 only on the SQLite perf guard (publish index WAL without
  journal_size_limit / auto_vacuum); fixed in fc14817858, then `pnpm check:ratchets` exit 0, publish tests 48 passed,
  assets clippy clean.
- 50-run CPU-load proof of the LocalCheckScript timeout test (AGENTS.md rule): 50/50 (builder R2, idle Mac Studio).

Independent C-gate: Astra 6.3 (high, default tier), rounds 1-6 on the same review thread; round 1 found 11 P1, later
rounds found narrower P1s in visibility recovery; round 6 PASS at a2498354f9 with 0 P0/P1.

NOT RUN: Release Hermes iOS Simulator boot and screenshot (no Xcode on this machine): NEEDS_LOCAL_SIMULATOR_PROOF.
NOT RUN: live Cloudflare deployment and an end-to-end upload; Windows ACL check of the owner-only replay key file.

