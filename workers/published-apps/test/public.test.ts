import { afterEach, describe, expect, it, vi } from "vitest";
import {
  createSnapshot,
  makeHarness,
  NOW,
  registerAccount,
  responseJson,
  snapshotId,
  TOKEN_A,
  TOKEN_B,
} from "./helpers";

const BASE_CSP =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; worker-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; sandbox allow-scripts allow-forms";
const FORM_CSP = BASE_CSP.replace("form-action 'none'", "form-action 'self'");
const PERMISSIONS_POLICY =
  "camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), bluetooth=(), clipboard-read=(), clipboard-write=(), display-capture=(), fullscreen=()";

function expectSecurityHeaders(
  response: Response,
  options: { formPage?: boolean; cacheControl?: string } = {},
) {
  expect(response.headers.get("Content-Security-Policy")).toBe(
    options.formPage ? FORM_CSP : BASE_CSP,
  );
  expect(response.headers.get("Content-Security-Policy")).not.toContain(
    "unsafe-eval",
  );
  expect(response.headers.get("Content-Security-Policy")).not.toContain(
    "allow-same-origin",
  );
  expect(response.headers.get("Content-Security-Policy")).not.toContain("nonce");
  expect(response.headers.get("Permissions-Policy")).toBe(PERMISSIONS_POLICY);
  expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
  expect(response.headers.get("Referrer-Policy")).toBe("no-referrer");
  expect(response.headers.get("X-Robots-Tag")).toBe("noindex, nofollow");
  expect(response.headers.get("Cache-Control")).toBe(
    options.cacheControl ?? "no-store",
  );
  expect(response.headers.get("Content-Type")).toBe("text/html; charset=utf-8");
}

afterEach(() => {
  vi.useRealTimers();
});

async function readyHarness() {
  const harness = makeHarness();
  await registerAccount(harness, TOKEN_A, "account-a");
  await registerAccount(harness, TOKEN_B, "account-b");
  return harness;
}

describe("public snapshot routes", () => {
  it("serves anyone_with_link content with exact sandbox headers", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { content: "<h1>Hello</h1>" });
    const response = await h.fetch(`/a/${id}`);

    expect(response.status).toBe(200);
    expect(await response.text()).toBe("<h1>Hello</h1>");
    expectSecurityHeaders(response, { cacheControl: "private, max-age=60" });
  });

  it("does not serve private_owner_only content without its owner cookie", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const response = await h.fetch(`/a/${id}`);

    expect(response.status).toBe(404);
    expect(await response.text()).toBe("Not found");
    expectSecurityHeaders(response);
  });

  it("uses an owner link once, sets the exact cookie, and opens the snapshot", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const linkResponse = await h.api(`/v1/snapshots/${id}/owner-link`, TOKEN_A, {
      method: "POST",
    });
    const link = await responseJson<{ url: string; expiresAtMs: number }>(
      linkResponse,
    );

    expect(linkResponse.status).toBe(200);
    expect(link.expiresAtMs).toBe(NOW + 60_000);
    const url = new URL(link.url);
    expect(url.origin).toBe("https://apps.example.test");
    expect(url.pathname).toBe(`/o/${id}`);
    expect(url.searchParams.get("t")).toMatch(/^[A-Za-z0-9_-]{40,}$/);

    const openResponse = await h.fetch(`${url.pathname}${url.search}`);
    expect(openResponse.status).toBe(303);
    expect(openResponse.headers.get("Location")).toBe(`/a/${id}`);
    expectSecurityHeaders(openResponse);
    const setCookie = openResponse.headers.get("Set-Cookie");
    expect(setCookie).toMatch(
      new RegExp(
        `^goat_owner_${id}=[^;]+; HttpOnly; Secure; SameSite=Strict; Path=/a/${id}; Max-Age=3600$`,
      ),
    );

    const cookie = setCookie?.split(";", 1)[0] ?? "";
    const snapshotResponse = await h.fetch(`/a/${id}`, {
      headers: { Cookie: cookie },
    });
    expect(snapshotResponse.status).toBe(200);
    expectSecurityHeaders(snapshotResponse);

    const replay = await h.fetch(`${url.pathname}${url.search}`);
    expect(replay.status).toBe(404);
    expectSecurityHeaders(replay);
  });

  it("expires owner links after 60 seconds", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const linkResponse = await h.api(`/v1/snapshots/${id}/owner-link`, TOKEN_A, {
      method: "POST",
    });
    const link = await responseJson<{ url: string }>(linkResponse);
    const url = new URL(link.url);

    vi.setSystemTime(NOW + 60_001);
    const response = await h.fetch(`${url.pathname}${url.search}`);
    expect(response.status).toBe(404);
    expect(response.headers.get("Set-Cookie")).toBeNull();
    expectSecurityHeaders(response);
  });

  it("expires owner cookies after one hour", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, { visibility: "private_owner_only" });
    const linkResponse = await h.api(`/v1/snapshots/${id}/owner-link`, TOKEN_A, {
      method: "POST",
    });
    const link = await responseJson<{ url: string }>(linkResponse);
    const url = new URL(link.url);
    const openResponse = await h.fetch(`${url.pathname}${url.search}`);
    const cookie = openResponse.headers.get("Set-Cookie")?.split(";", 1)[0] ?? "";

    vi.setSystemTime(NOW + 3_600_001);
    const response = await h.fetch(`/a/${id}`, { headers: { Cookie: cookie } });
    expect(response.status).toBe(404);
    expectSecurityHeaders(response);
  });

  it("redirects passcode viewers to a self-contained form with exact headers", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, {
      visibility: "passcode_protected",
      passcode: "a-secure-passcode",
    });

    const snapshotResponse = await h.fetch(`/a/${id}`);
    expect(snapshotResponse.status).toBe(303);
    expect(snapshotResponse.headers.get("Location")).toBe(`/p/${id}`);
    expectSecurityHeaders(snapshotResponse);

    const formResponse = await h.fetch(`/p/${id}`);
    expect(formResponse.status).toBe(200);
    expectSecurityHeaders(formResponse, { formPage: true });
    const form = await formResponse.text();
    expect(form).toContain(`action="/p/${id}"`);
    expect(form).toContain('type="password"');
    expect(form).not.toMatch(/(?:src|href)=["']https?:/);
  });

  it("locks out an IP and snapshot after five failures with backoff", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, {
      visibility: "passcode_protected",
      passcode: "a-secure-passcode",
    });
    const postPasscode = (passcode: string, ip = "192.0.2.10") =>
      h.fetch(`/p/${id}`, {
        method: "POST",
        headers: { "CF-Connecting-IP": ip },
        body: new URLSearchParams({ passcode }),
      });

    for (let attempt = 1; attempt <= 4; attempt += 1) {
      const failure = await postPasscode("wrong-passcode");
      expect(failure.status).toBe(401);
      expectSecurityHeaders(failure, { formPage: true });
    }
    const fifth = await postPasscode("wrong-passcode");
    expect(fifth.status).toBe(429);
    expect(fifth.headers.get("Retry-After")).toBe("60");
    expectSecurityHeaders(fifth, { formPage: true });
    const lockKey = [...h.kv.values.keys()].find((key) => key.includes(":lock:"));
    expect(lockKey).toBeDefined();
    expect(h.kv.values.get(lockKey ?? "")?.expiresAtMs).toBeDefined();

    const locked = await postPasscode("a-secure-passcode");
    expect(locked.status).toBe(429);
    expect(locked.headers.get("Set-Cookie")).toBeNull();

    const otherIp = await postPasscode("a-secure-passcode", "192.0.2.11");
    expect(otherIp.status).toBe(303);

    vi.setSystemTime(NOW + 60_001);
    const success = await postPasscode("a-secure-passcode");
    expect(success.status).toBe(303);
    expect(success.headers.get("Location")).toBe(`/a/${id}`);
    expectSecurityHeaders(success);
    const setCookie = success.headers.get("Set-Cookie");
    expect(setCookie).toMatch(
      new RegExp(
        `^goat_pass_${id}=[^;]+; HttpOnly; Secure; SameSite=Strict; Path=/a/${id}; Max-Age=3600$`,
      ),
    );

    const cookie = setCookie?.split(";", 1)[0] ?? "";
    const snapshotResponse = await h.fetch(`/a/${id}`, {
      headers: { Cookie: cookie },
    });
    expect(snapshotResponse.status).toBe(200);
    expectSecurityHeaders(snapshotResponse);

  });

  it("increases the lockout delay after another failure", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, {
      visibility: "passcode_protected",
      passcode: "a-secure-passcode",
    });
    const post = () =>
      h.fetch(`/p/${id}`, {
        method: "POST",
        headers: { "CF-Connecting-IP": "192.0.2.20" },
        body: new URLSearchParams({ passcode: "wrong-passcode" }),
      });
    for (let attempt = 0; attempt < 5; attempt += 1) await post();

    vi.setSystemTime(NOW + 60_001);
    const sixth = await post();
    expect(sixth.status).toBe(429);
    expect(sixth.headers.get("Retry-After")).toBe("120");
  });

  it("rejects a tampered passcode cookie", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, {
      visibility: "passcode_protected",
      passcode: "a-secure-passcode",
    });
    const success = await h.fetch(`/p/${id}`, {
      method: "POST",
      body: new URLSearchParams({ passcode: "a-secure-passcode" }),
    });
    const cookie = success.headers.get("Set-Cookie")?.split(";", 1)[0] ?? "";
    const tampered = `${cookie.slice(0, -1)}${cookie.endsWith("0") ? "1" : "0"}`;

    const response = await h.fetch(`/a/${id}`, {
      headers: { Cookie: tampered },
    });
    expect(response.status).toBe(303);
    expect(response.headers.get("Location")).toBe(`/p/${id}`);
    expectSecurityHeaders(response);
  });

  it("invalidates an earlier passcode cookie when the passcode changes", async () => {
    const h = await readyHarness();
    const id = await createSnapshot(h, {
      visibility: "passcode_protected",
      passcode: "the-first-passcode",
    });
    const first = await h.fetch(`/p/${id}`, {
      method: "POST",
      body: new URLSearchParams({ passcode: "the-first-passcode" }),
    });
    const oldCookie = first.headers.get("Set-Cookie")?.split(";", 1)[0] ?? "";

    const update = await h.api(`/v1/snapshots/${id}/visibility`, TOKEN_A, {
      method: "POST",
      body: JSON.stringify({
        visibility: "passcode_protected",
        passcode: "the-second-passcode",
        seq: 1,
      }),
    });
    expect(update.status).toBe(200);
    expect(
      (await h.fetch(`/a/${id}`, { headers: { Cookie: oldCookie } })).status,
    ).toBe(303);

    const second = await h.fetch(`/p/${id}`, {
      method: "POST",
      body: new URLSearchParams({ passcode: "the-second-passcode" }),
    });
    const newCookie = second.headers.get("Set-Cookie")?.split(";", 1)[0] ?? "";
    expect(second.status).toBe(303);
    expect(
      (await h.fetch(`/a/${id}`, { headers: { Cookie: newCookie } })).status,
    ).toBe(200);
  });

  it("returns detail-free 404 pages for expired and fenced snapshots", async () => {
    const h = await readyHarness();
    const expired = await createSnapshot(h, { id: snapshotId(10) });
    vi.setSystemTime(NOW + 3_600_001);
    const expiredResponse = await h.fetch(`/a/${expired}`);
    expect(expiredResponse.status).toBe(404);
    expect(await expiredResponse.text()).toBe("Not found");
    expectSecurityHeaders(expiredResponse, {
      cacheControl: "private, max-age=60",
    });

    vi.setSystemTime(NOW);
    const fenced = await createSnapshot(h, { id: snapshotId(11) });
    await h.api(`/v1/snapshots/${fenced}/fence-revoked`, TOKEN_A, {
      method: "POST",
    });
    for (const route of [`/a/${fenced}`, `/p/${fenced}`, `/o/${fenced}?t=anything`]) {
      const response = await h.fetch(route);
      expect(response.status).toBe(404);
      expect(await response.text()).toBe("Not found");
      expectSecurityHeaders(response);
    }
  });

  it("applies sandbox headers even to unknown public snapshot ids", async () => {
    const h = await readyHarness();
    for (const route of [
      `/a/${snapshotId(99)}`,
      `/p/${snapshotId(99)}`,
      `/o/${snapshotId(99)}?t=missing`,
    ]) {
      const response = await h.fetch(route);
      expect(response.status).toBe(404);
      expectSecurityHeaders(response);
    }
  });
});

it("serializes concurrent redemptions of an owner link", async () => {
  const h = await readyHarness();
  const id = await createSnapshot(h, { visibility: "private_owner_only" });
  const link = await responseJson<{ url: string }>(await h.api(`/v1/snapshots/${id}/owner-link`, TOKEN_A, { method: "POST" }));
  const url = new URL(link.url);
  const results = await Promise.all(Array.from({ length: 12 }, () => h.fetch(url.pathname + url.search)));
  expect(results.filter(r => r.status === 303)).toHaveLength(1);
  expect(results.filter(r => r.headers.has("Set-Cookie"))).toHaveLength(1);
});

it("records every concurrent rejected passcode attempt", async () => {
  const h = await readyHarness();
  const id = await createSnapshot(h, { visibility: "passcode_protected", passcode: "a-secure-passcode" });
  const results = await Promise.all(Array.from({ length: 8 }, () => h.fetch(`/p/${id}`, { method: "POST", headers: { "CF-Connecting-IP": "192.0.2.44" }, body: new URLSearchParams({ passcode: "wrong-passcode" }) })));
  expect(results.every(r => r.status === 401 || r.status === 429)).toBe(true);
  await h.waitForMirrors();
  const entry = [...h.kv.values.entries()].find(([key]) => key.includes(":lock:"));
  expect(JSON.parse(entry?.[1].value ?? "{}").failures).toBe(8);
});
