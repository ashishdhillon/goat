// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, it, vi } from "vitest";
import type { HostClient } from "../../host/client.ts";
import { PublishButton } from "./PublishButton.tsx";
import * as api from "./publishApi.ts";

vi.mock("./publishApi.ts", async (importOriginal) => ({ ...await importOriginal<typeof import("./publishApi.ts")>(), listPublishedApps: vi.fn() }));
(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
let root: ReturnType<typeof createRoot> | null = null;
afterEach(() => { act(() => root?.unmount()); document.body.innerHTML = ""; vi.clearAllMocks(); });

it("explains and disables Publish when this machine is not configured", async () => {
  vi.mocked(api.listPublishedApps).mockResolvedValue({ ok: true, value: { configured: false, apps: [], quota: { apps: 0, appsMax: 50, bytes: 0, bytesMax: 100, snapshotMax: 100 } } });
  const client = { subscribe: () => () => {}, getSnapshot: () => ({ connection: "open" }) } as unknown as HostClient;
  const host = document.createElement("div"); document.body.append(host); root = createRoot(host);
  await act(async () => root!.render(createElement(PublishButton, { client, artifactId: "art_1", version: 1 })));
  const button = host.querySelector<HTMLButtonElement>("[data-publish-artifact]")!;
  expect(button.disabled).toBe(true);
  expect(button.dataset.tooltip).toBe("Publishing is not set up on this machine");
  expect(button.title).toBe("");
});
