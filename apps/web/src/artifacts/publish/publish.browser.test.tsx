import "../../app.css";
import "../../index.css";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { demoWorld } from "../../host/demoWorld.ts";
import { FakeHost } from "../../host/fakeHost.ts";
import { HostClient } from "../../host/client.ts";
import { HostProvider } from "../../host/HostProvider.tsx";
import { memoryStorage } from "../../host/outbox.ts";
import { PublishButton } from "./PublishButton.tsx";
import { PublishedAppsTab } from "./PublishedAppsTab.tsx";

vi.mock("gt-react", () => ({ msg: (value: string) => value, useGT: () => (value: string) => value }));
(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
let cleanup: (() => void) | null = null;
afterEach(() => { cleanup?.(); cleanup = null; document.body.innerHTML = ""; document.documentElement.classList.remove("dark"); });

it("reviews and publishes a saved artifact, then lists it in Apps", async () => {
  await page.viewport(1100, 760);
  const host = new FakeHost(demoWorld(), { connect: "open", now: () => "2026-12-18T00:00:00.000Z" });
  host.enableArtifacts().seed({ machine: null, artifactId: "art_1", title: "Release report", kind: "html", texts: ["<!doctype html><h1>Release report</h1>"], createdAtMs: 1 });
  const client = new HostClient(host, { outbox: memoryStorage(), cache: null, demo: null });
  await vi.waitFor(() => expect(client.getSnapshot().connection).toBe("open"));
  const mount = document.createElement("div"); document.body.append(mount);
  const root = createRoot(mount);
  cleanup = () => { act(() => root.unmount()); mount.remove(); client.close(); };
  await act(async () => root.render(<HostProvider value={{ client, rawTransport: host, now: () => new Date("2026-12-18T00:00:00.000Z"), desktop: false, build: null }}>
    <PublishButton client={client} artifactId="art_1" version={1} />
    <PublishedAppsTab client={client} transport={host} />
  </HostProvider>));
  const publish = mount.querySelector<HTMLButtonElement>("[data-publish-artifact]")!;
  await expect.poll(() => publish.disabled).toBe(false);
  await act(async () => publish.click());
  await expect.poll(() => document.body.textContent).toContain("No secrets or local paths found");
  await page.screenshot({ path: "../../.vitest/publish-review-light.png" });
  const dialog = document.querySelector("[data-publish-review]")!;
  const confirm = [...dialog.querySelectorAll<HTMLButtonElement>("button")].find((button) => button.textContent === "Publish")!;
  await act(async () => confirm.click());
  await expect.poll(() => document.querySelector<HTMLInputElement>("[data-published-url]")?.value ?? "").toContain("https://apps.example.test/a/");
  const close = [...dialog.querySelectorAll<HTMLButtonElement>("button")].find((button) => button.textContent === "Cancel")!;
  await act(async () => close.click());
  await expect.poll(() => mount.querySelector("[data-published-app]")?.textContent ?? "").toContain("Release report");
  document.documentElement.classList.add("dark");
  await page.screenshot({ element: mount, path: "../../.vitest/published-apps-dark.png" });
});
