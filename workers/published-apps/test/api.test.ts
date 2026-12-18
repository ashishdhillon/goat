import { afterEach, describe, expect, it } from "vitest";
import {
  createSnapshot,
  makeHarness,
  NOW,
  registerAccount,
  responseJson,
  snapshotId,
  TOKEN_A,
  TOKEN_B,
  upload,
} from "./helpers";
import { vi } from "vitest";

afterEach(() => {
  vi.useRealTimers();
});

async function readyHarness() {
  const harness = makeHarness();
  await registerAccount(harness, TOKEN_A, "account-a");
  await registerAccount(harness, TOKEN_B, "account-b");
  return harness;
}

describe("account API", () => {
  it("rejects an unknown bearer token without revealing whether an id exists", async () => {
    const h = await readyHarness();
    const response = await upload(h, { token: "unknown-token" });

    expect(response.status).toBe(401);
    expect(await responseJson(response)).toEqual({ code: "unauthorized" });
  });

  it("creates an immutable snapshot", async () => {
    const h = await readyHarness();
    const response = await upload(h);

    expect(response.status).toBe(201);
    expect(await responseJson(response)).toEqual({
      snapshotId: snapshotId(1),
    });
    expect((await h.fetch(`/a/${snapshotId(1)}`)).status).toBe(200);
  });

  it.each(["pub_short", "pub_0123456789abcdef0123456789abcg", "other"])(
    "rejects invalid snapshot id %s",
    async (id) => {
      const h = await readyHarness();
      const response = await upload(h, { id });

      expect(response.status).toBe(400);
      expect(await responseJson(response)).toEqual({
        code: "invalid_snapshot_id",
      });
    },
  );

  it("rejects a content digest mismatch", async () => {
    const h = await readyHarness();
    const response = await upload(h, { publishedSha256: "0".repeat(64) });

    expect(response.status).toBe(400);
    expect(await responseJson(response)).toEqual({ code: "sha256_mismatch" });
    expect(h.r2.objects.size).toBe(0);
  });

  it("rejects a manifest digest mismatch", async () => {
    const h = await readyHarness();
    const response = await upload(h, { manifestSha256: "0".repeat(64) });

    expect(response.status).toBe(400);
    expect(await responseJson(response)).toEqual({ code: "sha256_mismatch" });
    expect(h.r2.objects.size).toBe(0);
  });

  it("accepts exactly 2 MiB and refuses larger content", async () => {
    const h = await readyHarness();
    const accepted = await upload(h, {
      content: new Uint8Array(2 * 1024 * 1024),
    });
    const refused = await upload(h, {
      id: snapshotId(2),
      content: new Uint8Array(2 * 1024 * 1024 + 1),
    });

    expect(accepted.status).toBe(201);
    expect(refused.status).toBe(413);
    expect(await responseJson(refused)).toEqual({ code: "snapshot_too_large" });
  });

  it("refuses an expiry beyond 90 days", async () => {
    const h = await readyHarness();
    const response = await upload(h, {
      expiresAtMs: NOW + 90 * 24 * 60 * 60 * 1000 + 1,
    });

    expect(response.status).toBe(400);
    expect(await responseJson(response)).toEqual({ code: "invalid_expiry" });
  });

  it("returns 200 for an idempotent PUT of the same bytes", async () => {
    const h = await readyHarness();
    await createSnapshot(h);
    const response = await upload(h, {
      visibility: "private_owner_only",
      expiresAtMs: NOW + 120_000,
    });

    expect(response.status).toBe(200);
    expect((await h.fetch(`/a/${snapshotId(1)}`)).status).toBe(200);
  });

  it("refuses different bytes for an existing id", async () => {
    const h = await readyHarness();
    await createSnapshot(h);
    const response = await upload(h, { content: "<h1>Different</h1>" });

    expect(response.status).toBe(409);
    expect(await responseJson(response)).toEqual({ code: "snapshot_conflict" });
  });

  it("fences a late PUT after revocation and is idempotent", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);

    expect(
      (await h.api(`/v1/snapshots/${id}/fence-revoked`, TOKEN_A, { method: "POST" }))
        .status,
    ).toBe(200);
    expect(
      (await h.api(`/v1/snapshots/${id}/fence-revoked`, TOKEN_A, { method: "POST" }))
        .status,
    ).toBe(200);
    expect(h.r2.objects.size).toBe(0);
    expect((await h.fetch(`/a/${id}`)).status).toBe(404);

    const latePut = await upload(h);
    expect(latePut.status).toBe(409);
    expect(await responseJson(latePut)).toEqual({ code: "snapshot_fenced" });
  });

  it("does not land an upload when its tombstone appears during the R2 write", async () => {
    const h = await readyHarness();
    const id = snapshotId(1);
    const originalPut = h.r2.put.bind(h.r2);
    h.r2.put = async (key, value) => {
      await originalPut(key, value);
      await h.kv.put(
        "accounts/account-a:tombstone:pub_00000000000000000000000000000001",
        "1",
      );
    };

    const response = await upload(h, { id });
    expect(response.status).toBe(409);
    expect(await responseJson(response)).toEqual({ code: "snapshot_fenced" });
    expect(h.r2.objects.size).toBe(0);
    expect(h.kv.values.has(`ids/${id}`)).toBe(false);
  });

  it("deletes content, writes a tombstone, and frees quota idempotently", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);

    expect(
      (await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "DELETE" })).status,
    ).toBe(200);
    expect(
      (await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "DELETE" })).status,
    ).toBe(200);
    expect(h.r2.objects.size).toBe(0);
    expect((await upload(h, { id: snapshotId(2) })).status).toBe(201);
    expect((await upload(h)).status).toBe(409);
  });

  it("enforces the 50 app quota", async () => {
    const h = await readyHarness();
    for (let index = 1; index <= 50; index += 1) {
      expect((await upload(h, { id: snapshotId(index) })).status).toBe(201);
    }

    const response = await upload(h, { id: snapshotId(51) });
    expect(response.status).toBe(429);
    expect(await responseJson(response)).toEqual({ code: "app_quota_exceeded" });

    await h.api(`/v1/snapshots/${snapshotId(50)}`, TOKEN_A, { method: "DELETE" });
    expect((await upload(h, { id: snapshotId(51) })).status).toBe(201);
  });

  it("enforces the 50 MiB byte quota", async () => {
    const h = await readyHarness();
    const content = new Uint8Array(2 * 1024 * 1024);
    for (let index = 1; index <= 25; index += 1) {
      expect((await upload(h, { id: snapshotId(index), content })).status).toBe(201);
    }

    const response = await upload(h, { id: snapshotId(26), content });
    expect(response.status).toBe(413);
    expect(await responseJson(response)).toEqual({ code: "byte_quota_exceeded" });

    await h.api(`/v1/snapshots/${snapshotId(25)}`, TOKEN_A, { method: "DELETE" });
    expect((await upload(h, { id: snapshotId(26), content })).status).toBe(201);
  });

  it("answers 404 for another account's snapshot operations", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });

    expect((await upload(h, { token: TOKEN_B })).status).toBe(404);
    expect(
      (await h.api(`/v1/snapshots/${id}`, TOKEN_B, { method: "DELETE" })).status,
    ).toBe(404);
    expect(
      (await h.api(`/v1/snapshots/${id}/fence-revoked`, TOKEN_B, { method: "POST" }))
        .status,
    ).toBe(404);
    expect(
      (
        await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_B, {
          method: "POST",
          body: JSON.stringify({ visibility: "anyone_with_link", seq: 1 }),
        })
      ).status,
    ).toBe(404);
    expect(
      (await h.api(`/v1/snapshots/${id}/owner-link`, TOKEN_B, { method: "POST" }))
        .status,
    ).toBe(404);
    expect((await h.fetch(`/a/${id}`)).status).toBe(404);
  });

  it("updates visibility and never stores a plaintext passcode", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);
    const passcode = "correct horse battery staple";
    const response = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST",
      body: JSON.stringify({ visibility: "passcode_protected", passcode, seq: 1 }),
    });

    expect(response.status).toBe(200);
    const serializedKv = JSON.stringify([...h.kv.values.values()]);
    expect(serializedKv).not.toContain(passcode);
    expect(serializedKv).toContain("saltHex");
    expect(serializedKv).toContain("hashHex");
  });

  it("reports committed visibility even when its KV mirror fails, and retries the mirror", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const put = h.kv.put.bind(h.kv);
    let fail = true;
    vi.spyOn(h.kv, "put").mockImplementation(async (key, value, options) => {
      if (fail && key.includes(`:meta:${id}`)) throw new Error("mirror unavailable");
      return put(key, value, options);
    });
    const response = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "anyone_with_link", seq: 1 }),
    });
    expect(response.status).toBe(200);
    expect((await h.fetch(`/a/${id}`)).status).toBe(200);
    fail = false;
    await h.fetch(`/a/${id}`);
    expect(JSON.stringify([...h.kv.values.values()])).toContain("anyone_with_link");
  });

  it("returns committed visibility when the KV mirror never resolves", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const put = h.kv.put.bind(h.kv);
    let stalled = true;
    vi.spyOn(h.kv, "put").mockImplementation((key, value, options) =>
      stalled && key.includes(`:meta:${id}`) ? new Promise<void>(() => {}) : put(key, value, options),
    );
    vi.useRealTimers();
    const response = await Promise.race([
      h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
        method: "POST", body: JSON.stringify({ visibility: "anyone_with_link", seq: 1 }),
      }),
      // discipline-allow: test-fixed-sleep upper bound proving the committed reply never waits on a mirror write that never settles; no child process
      new Promise<null>(resolve => setTimeout(() => resolve(null), 500)),
    ]);
    expect(response?.status).toBe(200);
    // discipline-allow: test-fixed-sleep waits past the coordinator's fixed 100 ms mirror-attempt timeout so the next access retries the mirror; no child process
    await new Promise(resolve => setTimeout(resolve, 150));
    stalled = false;
    expect((await h.fetch(`/a/${id}`)).status).toBe(200);
    await waitUntil(() => JSON.stringify([...h.kv.values.values()]).includes("anyone_with_link"));
  });

  it("repairs a newer mirror if an older stalled write completes late", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    await h.waitForMirrors();
    const put = h.kv.put.bind(h.kv);
    let release: (() => void) | undefined;
    let first = true;
    vi.spyOn(h.kv, "put").mockImplementation((key, value, options) => {
      if (first && key.includes(`:meta:${id}`)) {
        first = false;
        return new Promise<void>(resolve => { release = () => { void put(key, value, options).then(resolve); }; });
      }
      return put(key, value, options);
    });
    vi.useRealTimers();
    expect((await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "anyone_with_link", seq: 1 }),
    })).status).toBe(200);
    await waitUntil(() => release !== undefined);
    expect((await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "private_owner_only", seq: 2 }),
    })).status).toBe(200);
    expect(release).toBeDefined();
    release?.();
    await h.waitForMirrors();
    const entry = [...h.kv.values.entries()].find(([key]) => key.includes(`:meta:${id}`));
    expect(JSON.parse(entry?.[1].value ?? "{}").visibility).toBe("private_owner_only");
  });

  it("returns account-scoped authoritative snapshot state", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const response = await h.api(`/v1/snapshots/${id}`, TOKEN_A);
    expect(response.status).toBe(200);
    expect(await responseJson(response)).toEqual({ visibility: "private_owner_only", state: "active", seq: 0, changeId: null });
    expect((await h.api(`/v1/snapshots/${id}`, TOKEN_B)).status).toBe(404);
    expect((await h.fetch(`/v1/snapshots/${id}`)).status).toBe(401);
    expect((await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "DELETE" })).status).toBe(200);
    const revoked = await h.api(`/v1/snapshots/${id}`, TOKEN_A);
    expect(revoked.status).toBe(200);
    expect(await responseJson(revoked)).toEqual({ visibility: "private_owner_only", state: "revoked", seq: 0, changeId: null });
  });

  it("returns the change id of the committed visibility update", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "passcode_protected", passcode: "first-passcode" });
    const changeId = "0123456789abcdef0123456789abcdef";
    const response = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "passcode_protected", passcode: "second-passcode", seq: 1, changeId }),
    });
    expect(response.status).toBe(200);
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toEqual({
      visibility: "passcode_protected", state: "active", seq: 1, changeId,
    });
  });

  it("keeps a newer visibility change when a superseded request arrives late", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const older = { visibility: "anyone_with_link", seq: 1, changeId: "11111111111111111111111111111111" };
    const newer = { visibility: "private_owner_only", seq: 2, changeId: "22222222222222222222222222222222" };
    const post = (body: object) => h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify(body),
    });
    // The older request was issued first but delayed in transit.
    expect((await post(newer)).status).toBe(200);
    const stale = await post(older);
    expect(stale.status).toBe(409);
    expect(await responseJson(stale)).toMatchObject({ code: "stale_visibility_change", visibility: newer.visibility, seq: 2 });
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toEqual({
      visibility: newer.visibility, state: "active", seq: 2, changeId: newer.changeId,
    });
  });

  it("reports an applied pending change and a superseding change at the barrier", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({ seq: 0, visibility: "private_owner_only" });
    const post = (action: string, body: object) => h.api(`/v1/snapshots/${id}/${action}`, TOKEN_A, { method: "POST", body: JSON.stringify(body) });
    expect((await post("visibility", { visibility: "anyone_with_link", seq: 1 })).status).toBe(200);
    const applied = await post("visibility-barrier", { pendingSeq: 1, seq: 2 });
    expect(await responseJson(applied)).toMatchObject({ visibility: "anyone_with_link", seq: 1, applied: true });
    expect((await post("visibility", { visibility: "private_owner_only", seq: 3 })).status).toBe(200);
    const superseded = await post("visibility-barrier", { pendingSeq: 1, seq: 2 });
    expect(await responseJson(superseded)).toMatchObject({ visibility: "private_owner_only", seq: 3, applied: false, superseded: true });
  });

  it("fences a delayed visibility change without changing visibility", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "passcode_protected", passcode: "first-passcode" });
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({
      visibility: "passcode_protected", state: "active", seq: 0,
    });
    const barrier = await h.api(`/v1/snapshots/${id}/visibility-barrier`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ pendingSeq: 1, seq: 2 }),
    });
    expect(barrier.status).toBe(200);
    expect(await responseJson(barrier)).toMatchObject({ visibility: "passcode_protected", seq: 2, applied: false });
    const late = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "anyone_with_link", seq: 1 }),
    });
    expect(late.status).toBe(409);
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({
      visibility: "passcode_protected", state: "active", seq: 2,
    });
    expect((await h.fetch(`/a/${id}`)).status).not.toBe(200);
    const login = await h.fetch(`/p/${id}`, {
      method: "POST", body: new URLSearchParams({ passcode: "first-passcode" }),
    });
    const cookie = login.headers.get("Set-Cookie")?.split(";", 1)[0] ?? "";
    expect((await h.fetch(`/a/${id}`, { headers: { Cookie: cookie } })).status).toBe(200);
    await h.waitForMirrors();
    h.restartCoordinators();
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({ seq: 2, visibility: "passcode_protected" });
    expect((await h.api(`/v1/snapshots/${id}/visibility-barrier`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ pendingSeq: 1, seq: 2 }),
    })).status).toBe(200);
    expect((await h.api(`/v1/snapshots/${id}/visibility-barrier`, TOKEN_B, {
      method: "POST", body: JSON.stringify({ pendingSeq: 2, seq: 3 }),
    })).status).toBe(404);
  });

  it("rejects missing and invalid sequences on visibility operations", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);
    for (const seq of [undefined, -1, 1.5, "1", Number.MAX_SAFE_INTEGER + 1]) {
      for (const action of ["visibility", "visibility-barrier"]) {
        const response = await h.api(`/v1/snapshots/${id}/${action}`, TOKEN_A, {
          method: "POST", body: JSON.stringify({ visibility: "private_owner_only", seq }),
        });
        expect(response.status).toBe(400);
      }
    }
    for (const body of [{ seq: 2 }, { pendingSeq: 1, seq: 3 }, { pendingSeq: -1, seq: 0 }, { pendingSeq: Number.MAX_SAFE_INTEGER, seq: Number.MAX_SAFE_INTEGER + 1 }]) {
      expect((await h.api(`/v1/snapshots/${id}/visibility-barrier`, TOKEN_A, { method: "POST", body: JSON.stringify(body) })).status).toBe(400);
    }
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({ seq: 0, visibility: "anyone_with_link" });
  });

  it("persists an initial sequence and keeps it after revocation", async () => {
    const h = await readyHarness();
    expect((await upload(h, { seq: -1 })).status).toBe(400);
    const id = await createSnapshot(h, { seq: 7 });
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({ seq: 7 });
    const stale = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "private_owner_only", seq: 7 }),
    });
    expect(stale.status).toBe(409);
    expect((await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "DELETE" })).status).toBe(200);
    expect(await responseJson(await h.api(`/v1/snapshots/${id}`, TOKEN_A))).toMatchObject({ state: "revoked", seq: 7 });
  });

  it("does not serve a snapshot from a stale public mirror after it becomes private", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);
    const put = h.kv.put.bind(h.kv);
    vi.spyOn(h.kv, "put").mockImplementation(async (key, value, options) => {
      if (key.includes(`:meta:${id}`)) throw new Error("mirror unavailable");
      return put(key, value, options);
    });
    expect((await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST", body: JSON.stringify({ visibility: "private_owner_only", seq: 1 }),
    })).status).toBe(200);
    expect((await h.fetch(`/a/${id}`)).status).toBe(404);
  });

  it("retries a failed metadata deletion on a later access", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h);
    const remove = h.kv.delete.bind(h.kv);
    let fail = true;
    vi.spyOn(h.kv, "delete").mockImplementation(async key => {
      if (fail && key.includes(`:meta:${id}`)) throw new Error("mirror unavailable");
      return remove(key);
    });
    expect((await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "DELETE" })).status).toBe(200);
    fail = false;
    await h.fetch(`/a/${id}`);
    expect([...h.kv.values.keys()].some(key => key.includes(`:meta:${id}`))).toBe(false);
  });

  it.each([
    ["passcode_protected", undefined, 400],
    ["passcode_protected", "short", 400],
    ["anyone_with_link", "unexpected-passcode", 400],
  ])("validates passcode presence for %s", async (visibility, passcode, status) => {
    const h = await readyHarness();
    const response = await upload(h, {
      visibility: visibility as "anyone_with_link" | "passcode_protected",
      ...(passcode === undefined ? {} : { passcode }),
    });

    expect(response.status).toBe(status);
    expect(await responseJson(response)).toEqual({ code: "invalid_passcode" });
  });

  it("answers 404 for unknown routes", async () => {
    const h = await readyHarness();
    expect((await h.fetch("/not-a-route")).status).toBe(404);
    expect((await h.api("/v1/not-a-route")).status).toBe(404);
  });
});

it("accepts the host visibility and returns the authoritative account", async () => {
  const h = await readyHarness();
  const id = snapshotId(91);
  const content = "body";
  const { hashHex } = await import("./helpers");
  const digest = hashHex(content);
  const manifest = { snapshotId: id, artifactId: "art_1", versionId: "ver_1", version: 1, kind: "html", title: "title", metadata: {}, publishedSha256: digest, bytes: 4, visibility: "anyone_with_link", createdAtMs: NOW, expiresAtMs: NOW + 60000 };
  const response = await h.api(`/v1/snapshots/${id}`, TOKEN_A, { method: "PUT", body: JSON.stringify({ manifest, contentBase64: "Ym9keQ==", publishedSha256: digest, visibility: manifest.visibility, expiresAtMs: manifest.expiresAtMs }) });
  expect(response.status).toBe(201);
  expect(await responseJson(await h.api('/v1/account'))).toEqual({ accountId: 'account-a' });
  expect((await h.api('/v1/account', 'unknown')).status).toBe(401);
});

it("permanently fences a snapshot against every account", async () => {
  const h = await readyHarness();
  const id = await createSnapshot(h);
  await h.api(`/v1/snapshots/${id}/fence-revoked`, TOKEN_A, { method: 'POST' });
  expect((await upload(h, { id, token: TOKEN_B })).status).not.toBe(201);
  expect((await h.fetch(`/a/${id}`)).status).toBe(404);
});

it("serializes competing accounts and fencing of an ID", async () => {
  const h = await readyHarness();
  const id = snapshotId(92);
  const attempts = await Promise.all([upload(h, { id, token: TOKEN_A }), upload(h, { id, token: TOKEN_B })]);
  expect(attempts.map(r => r.status).sort()).toEqual([201, 404]);
  const winner = attempts[0]?.status === 201 ? TOKEN_A : TOKEN_B;
  const loser = winner === TOKEN_A ? TOKEN_B : TOKEN_A;
  expect((await h.api(`/v1/snapshots/${id}/fence-revoked`, winner, { method: "POST" })).status).toBe(200);
  expect((await upload(h, { id, token: loser })).status).toBe(404);
  expect((await upload(h, { id, token: winner })).status).toBe(409);
});

/** Polls a condition every few milliseconds, failing after a bounded wait (no fixed sleeps). */
async function waitUntil(condition: () => boolean, timeoutMs = 5_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!condition()) {
    if (Date.now() > deadline) throw new Error("condition not met in time");
    // discipline-allow: test-fixed-sleep polling interval of a bounded wait on an observable condition; no child process
    await new Promise(resolve => setTimeout(resolve, 5));
  }
}
