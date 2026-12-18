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
          body: JSON.stringify({ visibility: "any_with_link" }),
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
      body: JSON.stringify({ visibility: "passcode_protected", passcode }),
    });

    expect(response.status).toBe(200);
    const serializedKv = JSON.stringify([...h.kv.values.values()]);
    expect(serializedKv).not.toContain(passcode);
    expect(serializedKv).toContain("saltHex");
    expect(serializedKv).toContain("hashHex");
  });

  it.each([
    ["passcode_protected", undefined, 400],
    ["passcode_protected", "short", 400],
    ["any_with_link", "unexpected-passcode", 400],
  ])("validates passcode presence for %s", async (visibility, passcode, status) => {
    const h = await readyHarness();
    const response = await upload(h, {
      visibility: visibility as "any_with_link" | "passcode_protected",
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
