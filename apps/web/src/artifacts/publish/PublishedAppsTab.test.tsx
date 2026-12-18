// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { HostClient } from "../../host/client.ts";
import * as shell from "../../surfaces.shell.ts";
import { PublishedAppsTab } from "./PublishedAppsTab.tsx";
import * as api from "./publishApi.ts";

(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("./publishApi.ts", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./publishApi.ts")>();
  return { ...actual, listPublishedApps: vi.fn(), watchPublishedApps: vi.fn(), updatePublishedAppVisibility: vi.fn(), unpublishArtifactSnapshot: vi.fn(), openPublishedApp: vi.fn() };
});
vi.mock("../../surfaces.shell.ts", () => ({ openExternalUrl: vi.fn(() => Promise.resolve()) }));
const app = { snapshotId: "snap_1", artifactId: "art_1", versionId: "ver_1", version: 1, title: "Portal", visibility: "anyone_with_link", state: "active", url: "https://apps.example.test/a/snap_1", createdAtMs: 1, expiresAtMs: 86_400_001, publishedBytes: 512 } as const;
const result = { configured: true, apps: [app], quota: { apps: 1, appsMax: 50, bytes: 512, bytesMax: 1000, snapshotMax: 2000 } };
let root: ReturnType<typeof createRoot> | null = null;
async function flush() { for (let i = 0; i < 8; i += 1) await act(async () => { await Promise.resolve(); }); }
async function render() {
  const host = document.createElement("div"); document.body.append(host); root = createRoot(host);
  act(() => root!.render(createElement(PublishedAppsTab, { client: {} as HostClient })));
  await flush(); return host;
}
afterEach(() => { act(() => root?.unmount()); document.body.innerHTML = ""; vi.clearAllMocks(); });

describe("PublishedAppsTab", () => {
  it("lists apps, changes visibility, revokes, and refreshes on host changes", async () => {
    let changed: (() => void) | undefined;
    vi.mocked(api.listPublishedApps).mockResolvedValue({ ok: true, value: result });
    vi.mocked(api.watchPublishedApps).mockImplementation((_client, _transport, cb) => { changed = cb; return () => {}; });
    vi.mocked(api.updatePublishedAppVisibility).mockResolvedValue({ ok: true, value: { ...app, visibility: "private_owner_only", url: null } });
    vi.mocked(api.unpublishArtifactSnapshot).mockResolvedValue({ ok: true, value: { ...app, state: "revoked" } });
    const host = await render();
    expect(host.textContent).toContain("Portal"); expect(host.textContent).toContain("Anyone with the link");
    await act(async () => changed?.()); await flush();
    expect(vi.mocked(api.listPublishedApps)).toHaveBeenCalledTimes(2);
    const select = host.querySelector<HTMLSelectElement>("[data-app-visibility]")!;
    await act(async () => { select.value = "private_owner_only"; select.dispatchEvent(new Event("change", { bubbles: true })); }); await flush();
    expect(vi.mocked(api.updatePublishedAppVisibility)).toHaveBeenCalled();
    const revoke = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Revoke")!;
    await act(async () => revoke.click()); await flush();
    expect(vi.mocked(api.unpublishArtifactSnapshot)).toHaveBeenCalled();
  });
  it("explains the empty and not-configured states", async () => {
    vi.mocked(api.listPublishedApps).mockResolvedValueOnce({ ok: true, value: { ...result, apps: [] } }).mockResolvedValueOnce({ ok: true, value: { ...result, apps: [], configured: false } });
    vi.mocked(api.watchPublishedApps).mockReturnValue(() => {});
    const host = await render(); expect(host.textContent).toContain("Publish an artifact");
    act(() => root?.unmount()); document.body.innerHTML = "";
    const next = await render(); expect(next.textContent).toContain("Publishing is not set up on this machine");
  });
  it("mints a fresh owner link for every private Open without exposing or copying it", async () => {
    const privateApp = { ...app, visibility: "private_owner_only", url: "https://apps.example.test/stale-private-url" } as const;
    vi.mocked(api.listPublishedApps).mockResolvedValue({ ok: true, value: { ...result, apps: [privateApp] } });
    vi.mocked(api.watchPublishedApps).mockReturnValue(() => {});
    vi.mocked(api.openPublishedApp)
      .mockResolvedValueOnce({ ok: true, value: { url: "https://apps.example.test/o/snap_1?t=1", expiresAtMs: 2000 } })
      .mockResolvedValueOnce({ ok: true, value: { url: "https://apps.example.test/o/snap_1?t=2", expiresAtMs: 3000 } });
    const host = await render();
    expect(host.textContent).not.toContain("Copy link");
    expect(host.textContent).not.toContain("stale-private-url");
    const open = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Open")!;
    await act(async () => open.click()); await flush();
    await act(async () => open.click()); await flush();
    expect(vi.mocked(api.openPublishedApp)).toHaveBeenCalledTimes(2);
    expect(vi.mocked(shell.openExternalUrl).mock.calls).toEqual([
      ["https://apps.example.test/o/snap_1?t=1"],
      ["https://apps.example.test/o/snap_1?t=2"],
    ]);
    expect(host.textContent).not.toContain("Copy link");
    expect(host.querySelector("[data-published-url]")).toBeNull();
  });

  it("retries an unconfirmed visibility change with the same request id and starts a new id for a new choice", async () => {
    vi.mocked(api.listPublishedApps).mockResolvedValue({ ok: true, value: result });
    vi.mocked(api.watchPublishedApps).mockReturnValue(() => {});
    vi.mocked(api.updatePublishedAppVisibility)
      .mockResolvedValueOnce({ ok: false, code: "unavailable", reason: "visibility_unconfirmed", message: "not confirmed", retryable: true })
      .mockResolvedValueOnce({ ok: false, code: "unavailable", reason: "visibility_unconfirmed", message: "not confirmed", retryable: true })
      .mockResolvedValueOnce({ ok: true, value: { ...app, visibility: "private_owner_only", url: null } });
    const host = await render();
    const select = host.querySelector<HTMLSelectElement>("[data-app-visibility]")!;
    await act(async () => { select.value = "private_owner_only"; select.dispatchEvent(new Event("change", { bubbles: true })); }); await flush();
    expect(host.textContent).toContain("could not be confirmed");
    const retry = host.querySelector<HTMLButtonElement>("[data-app-visibility-retry]")!;
    expect(retry).not.toBeNull();
    await act(async () => retry.click()); await flush();
    const calls = vi.mocked(api.updatePublishedAppVisibility).mock.calls;
    expect(calls).toHaveLength(2);
    expect(calls[1]![1]).toEqual(calls[0]![1]);
    expect(calls[1]![2]).toBe(calls[0]![2]);
    expect(typeof calls[0]![2]).toBe("string");
    const again = host.querySelector<HTMLSelectElement>("[data-app-visibility]")!;
    await act(async () => { again.value = "private_owner_only"; again.dispatchEvent(new Event("change", { bubbles: true })); }); await flush();
    expect(calls).toHaveLength(3);
    expect(calls[2]![2]).not.toBe(calls[0]![2]);
    expect(host.querySelector("[data-app-visibility-retry]")).toBeNull();
  });
});
