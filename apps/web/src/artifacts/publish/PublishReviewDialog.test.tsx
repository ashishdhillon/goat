// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ArtifactPublishReviewChallenge, PublishedAppSummary } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import * as shell from "../../surfaces.shell.ts";
import { PublishReviewDialog } from "./PublishReviewDialog.tsx";
import * as api from "./publishApi.ts";

vi.mock("gt-react", () => ({ msg: (value: string) => value, useGT: () => (value: string) => value }));
(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

function setInput(input: HTMLInputElement, value: string) {
  Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set?.call(input, value);
  input.dispatchEvent(new Event("input", { bubbles: true }));
}

vi.mock("./publishApi.ts", async (importOriginal) => {
  const actual = await importOriginal<typeof import("./publishApi.ts")>();
  return { ...actual, scanArtifactForPublish: vi.fn(), publishArtifactSnapshot: vi.fn(), unpublishArtifactSnapshot: vi.fn(), openPublishedApp: vi.fn() };
});
vi.mock("../../surfaces.shell.ts", () => ({ openExternalUrl: vi.fn(() => Promise.resolve()) }));

const client = { command: vi.fn() } as unknown as HostClient;
const summary: PublishedAppSummary = {
  snapshotId: "snap_1", artifactId: "art_1", versionId: "ver_1", version: 3, title: "Report",
  visibility: "anyone_with_link", state: "active", url: "https://apps.example.test/a/snap_1",
  createdAtMs: 10, expiresAtMs: 1000, publishedBytes: 120,
};
function challenge(findings: ArtifactPublishReviewChallenge["findings"] = []): ArtifactPublishReviewChallenge {
  return {
    approvalId: "approval_1", ownerSessionId: "owner", accountId: "account", artifactId: "art_1", versionId: "ver_1",
    sourceSha256: "a".repeat(64), publishedSha256: "b".repeat(64), externalManifestSha256: "c".repeat(64),
    visibility: "anyone_with_link", expiresAtMs: 1000, uploadDestination: "https://apps.example.test/upload",
    challengeSha256: "d".repeat(64), findings, secretFindingsPresent: findings.some((f) => f.kind === "secret"),
    localPathPreview: findings.some((f) => f.kind === "local_path") ? ["~/Private/report.txt"] : [],
    publishedBytes: 120, quota: { apps: 1, appsMax: 50, bytes: 200, bytesMax: 5000, snapshotMax: 2000 },
  };
}

let root: ReturnType<typeof createRoot> | null = null;
let container: HTMLDivElement | null = null;
async function flush() { for (let i = 0; i < 8; i += 1) await act(async () => { await Promise.resolve(); }); }
async function render(props: Partial<Parameters<typeof PublishReviewDialog>[0]> = {}) {
  container = document.createElement("div"); document.body.append(container); root = createRoot(container);
  act(() => root!.render(createElement(PublishReviewDialog, {
    client, artifactId: "art_1", version: 3, open: true, onClose: () => {}, ...props,
  })));
  await flush();
}
async function click(target: Element | null) { await act(async () => { (target as HTMLButtonElement).click(); }); await flush(); }
function button(name: string) { const all = [...document.querySelectorAll<HTMLButtonElement>("button")]; return all.find((b) => b.textContent === name) ?? all.find((b) => b.textContent?.includes(name)) ?? null; }

beforeEach(() => {
  vi.mocked(api.scanArtifactForPublish).mockResolvedValue({ ok: true, value: challenge() });
  vi.mocked(api.publishArtifactSnapshot).mockResolvedValue({ ok: true, value: summary });
  vi.mocked(api.unpublishArtifactSnapshot).mockResolvedValue({ ok: true, value: { ...summary, state: "revoked" } });
  vi.mocked(api.openPublishedApp).mockResolvedValue({ ok: true, value: { url: "https://apps.example.test/o/snap_1?t=1", expiresAtMs: 2000 } });
});
afterEach(() => { act(() => root?.unmount()); container?.remove(); root = null; container = null; vi.clearAllMocks(); document.body.innerHTML = ""; });

describe("PublishReviewDialog", () => {
  it("publishes a clean scan and shows a copyable link and Revoke", async () => {
    await render();
    expect(document.body.textContent).toContain("No secrets or local paths found");
    await click(button("Publish"));
    expect(vi.mocked(api.publishArtifactSnapshot)).toHaveBeenCalledWith(client, expect.objectContaining({ approvalId: "approval_1", challengeSha256: "d".repeat(64), publishRedactedCopy: false }), expect.any(String));
    expect(document.querySelector<HTMLInputElement>("[data-published-url]")?.value).toContain(summary.url);
    await click(button("Revoke"));
    expect(vi.mocked(api.unpublishArtifactSnapshot)).toHaveBeenCalled();
  });

  it("requires explicit approval for local path findings", async () => {
    vi.mocked(api.scanArtifactForPublish).mockResolvedValue({ ok: true, value: challenge([{ line: 4, kind: "local_path", field: "body" }]) });
    await render();
    expect(document.body.textContent).toContain("~/Private/report.txt");
    expect(button("Publish")?.disabled).toBe(true);
    const approval = document.querySelector<HTMLInputElement>("[data-approve-local-paths]");
    await act(async () => { approval?.click(); }); await flush();
    expect(button("Publish")?.disabled).toBe(false);
    await click(button("Publish"));
    expect(vi.mocked(api.publishArtifactSnapshot).mock.calls[0]?.[1]).toMatchObject({ approveLocalPaths: true });
  });

  it("requires local path approval from findings even when the preview is empty", async () => {
    vi.mocked(api.scanArtifactForPublish).mockResolvedValue({ ok: true, value: {
      ...challenge([{ line: 4, kind: "local_path", field: "body" }]),
      localPathPreview: [],
    } });
    await render();
    expect(document.querySelector("[data-approve-local-paths]")).not.toBeNull();
    expect(button("Publish")?.disabled).toBe(true);
  });

  it("mints a fresh owner link for every private Open without storing, displaying or copying it", async () => {
    vi.mocked(api.publishArtifactSnapshot).mockResolvedValue({ ok: true, value: {
      ...summary,
      visibility: "private_owner_only",
      url: null,
    } });
    vi.mocked(api.openPublishedApp)
      .mockResolvedValueOnce({ ok: true, value: { url: "https://apps.example.test/o/snap_1?t=1", expiresAtMs: 2000 } })
      .mockResolvedValueOnce({ ok: true, value: { url: "https://apps.example.test/o/snap_1?t=2", expiresAtMs: 3000 } });
    await render();
    await click(button("Publish"));
    expect(document.querySelector("[data-published-url]")).toBeNull();
    expect(button("Copy link")).toBeNull();
    await click(button("Open"));
    expect(document.querySelector("[data-published-url]")).toBeNull();
    expect(button("Copy link")).toBeNull();
    await click(button("Open"));
    expect(vi.mocked(api.openPublishedApp)).toHaveBeenCalledTimes(2);
    expect(vi.mocked(shell.openExternalUrl).mock.calls).toEqual([
      ["https://apps.example.test/o/snap_1?t=1"],
      ["https://apps.example.test/o/snap_1?t=2"],
    ]);
    expect(document.body.textContent).not.toContain("/o/snap_1");
  });

  it("hard-blocks secrets and requires a second confirmation for a redacted copy", async () => {
    vi.mocked(api.scanArtifactForPublish).mockResolvedValue({ ok: true, value: challenge([{ line: 7, kind: "secret", field: "metadata" }]) });
    await render();
    expect(button("Publish")?.disabled).toBe(true);
    await click(button("Publish redacted copy"));
    expect(vi.mocked(api.publishArtifactSnapshot)).not.toHaveBeenCalled();
    expect(document.body.textContent).toContain("redacted copy");
    await click(button("Confirm redacted publish"));
    expect(vi.mocked(api.publishArtifactSnapshot).mock.calls[0]?.[1]).toMatchObject({ publishRedactedCopy: true });
  });

  it("validates passcode length and clears it after submit", async () => {
    await render();
    const visibility = document.querySelector<HTMLSelectElement>("[data-publish-visibility]")!;
    await act(async () => { visibility.value = "passcode_protected"; visibility.dispatchEvent(new Event("change", { bubbles: true })); }); await flush();
    const passcode = document.querySelector<HTMLInputElement>("[data-publish-passcode]")!;
    await act(async () => { setInput(passcode, "short"); }); await flush();
    expect(button("Publish")?.disabled).toBe(true);
    expect(document.body.textContent).toContain("8–128");
    await act(async () => { setInput(passcode, "long-enough"); }); await flush();
    await click(button("Publish"));
    expect(vi.mocked(api.publishArtifactSnapshot).mock.calls[0]?.[1]).toMatchObject({ passcode: "long-enough" });
    expect(document.querySelector("[data-publish-passcode]")).toBeNull();
    expect(passcode.value).toBe("");
  });

  it("reuses one clientRequestId across retries and rescans an expired challenge", async () => {
    vi.mocked(api.publishArtifactSnapshot)
      .mockResolvedValueOnce({ ok: false, code: "unavailable", reason: "publish_unavailable", message: "offline", retryable: true })
      .mockResolvedValueOnce({ ok: true, value: summary });
    await render();
    await click(button("Publish")); await click(button("Try again"));
    const calls = vi.mocked(api.publishArtifactSnapshot).mock.calls;
    expect(calls).toHaveLength(2); expect(calls[0]?.[2]).toBe(calls[1]?.[2]);
  });

  it("rescans an expired challenge before another publish", async () => {
    vi.mocked(api.publishArtifactSnapshot).mockResolvedValueOnce({ ok: false, code: "conflict", reason: "challenge_expired", message: "expired", retryable: false });
    await render();
    await click(button("Publish"));
    expect(vi.mocked(api.scanArtifactForPublish)).toHaveBeenCalledTimes(2);
  });
});
