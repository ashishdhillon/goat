# Published apps Worker

This private Cloudflare Worker stores immutable published HTML snapshots in R2 and serves them from a separate sandbox origin. KV holds token digests, account-scoped metadata and tombstones, owner-link tokens, and passcode lockouts. The Worker has no public bucket or snapshot listing route.

The committed `wrangler.toml` contains placeholders. Deployment and token provisioning are owner operations, and this lane does not perform either one.

## Owner deployment

1. Create a private R2 bucket and a KV namespace with Wrangler.

   ```sh
   wrangler r2 bucket create <private-snapshot-bucket>
   wrangler kv namespace create META
   ```

2. Copy `wrangler.toml` to the ignored `wrangler.local.toml`. Replace the bucket and KV placeholders with the provisioned values. Do not commit the local file.
3. Provision a high-entropy cookie signing secret. Wrangler reads the secret from standard input, so it is not written to a file.

   ```sh
   openssl rand -base64 32 | wrangler secret put COOKIE_KEY --config workers/published-apps/wrangler.local.toml
   ```

4. Attach the Worker to a dedicated sandbox hostname. This hostname must not share an origin with the hosted web product.
5. Deploy from the repository root.

   ```sh
   wrangler deploy --config workers/published-apps/wrangler.local.toml
   ```

## Owner token minting

Run the mint script with an account identifier. It generates a random token, prints the raw token once, and prints the Wrangler command that stores only `tok:<sha256(token)> -> accountId` in KV. The script does not write the token or any other secret to disk.

```sh
pnpm --filter @goat2/published-apps-worker mint-token -- <accountId>
```

Run the printed KV command after creating `wrangler.local.toml`, then configure the owning host with the deployed HTTPS endpoint and the raw token through `GOAT2_ARTIFACTS_PUBLISH_ENDPOINT` and `GOAT2_ARTIFACTS_PUBLISH_TOKEN`. Keep the raw token out of shell history, logs, source control, and issue reports.

To rotate a token, mint and register its replacement, update the host, verify publishing, and remove the old `tok:` key. Account identifiers may contain letters, digits, underscores, and hyphens, with a maximum length of 128.

## Local verification

```sh
pnpm --filter @goat2/published-apps-worker test
pnpm --filter @goat2/published-apps-worker typecheck
```

Tests use in-memory R2 and KV fakes. No Cloudflare account or network access is needed for verification.


### Account identity and coordination

`GET /v1/account` with `Authorization: Bearer <token>` returns `{ "accountId": "..." }`, the account ID assigned by the Worker. Unknown tokens return 401.

The `COORDINATOR` Durable Object binding and SQLite migration are required. Each snapshot ID has a durable owner and permanent revocation fence. Owner-link redemption, passcode attempts, public reads, and snapshot changes are serialized per ID. A first PUT reserves the ID for its authenticated account even if the upload later fails; retries by that account are allowed until the ID is fenced. Requests rejected during a passcode lockout count as attempts without extending the current lockout.

### Visibility ordering

Snapshot API requests use `Authorization: Bearer <token>` and are scoped to the owning account. The initial `PUT /v1/snapshots/:id` accepts an optional nonnegative safe-integer `seq`, defaulting to 0. Existing snapshots without a sequence also start at 0. `GET /v1/snapshots/:id` returns the authoritative `visibility`, `state` (`active` or `revoked`), `seq`, and optional change ID echo.

`POST /v1/snapshots/:id/visibility` accepts `{ "visibility": "...", "passcode": "...", "seq": 1 }`; supply a passcode only for `passcode_protected`. A strictly greater sequence atomically updates visibility, passcode hash, and sequence; a stale change returns 409 with the authoritative visibility and sequence. `POST /v1/snapshots/:id/visibility-barrier` accepts `{ "pendingSeq": 1, "seq": 2 }`, with `seq` exactly one greater. If the stored sequence is lower, it advances to `seq` without changing visibility or passcode and returns `applied: false`. If it equals `pendingSeq`, the change applied and the response has `applied: true` without advancing the sequence. If it is greater, the response has `applied: false, superseded: true` without changing the record. Every barrier response returns the authoritative visibility and sequence. Invalid sequences return 400. Operations are serialized per snapshot and persisted by the coordinator; KV mirrors are best-effort.
