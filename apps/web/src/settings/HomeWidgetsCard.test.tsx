// @vitest-environment jsdom
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { HostClient } from "../host/client.ts";
import type { ConnectionState } from "../host/transport.ts";
import type { HomeWidgetSnapshot, HomeWidgetSpec } from "@goat2/contracts-rs";
import { HomeWidgetsCard } from "./HomeWidgetsCard.tsx";
import * as api from "../artifacts/publish/publishApi.ts";

(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

vi.mock("../artifacts/publish/publishApi.ts", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../artifacts/publish/publishApi.ts")>();
  return { ...actual, listHomeWidgets: vi.fn(), subscribeHomeWidgets: vi.fn(), upsertHomeWidgetSpec: vi.fn(), deleteHomeWidgetSpec: vi.fn(), runHomeWidgetNow: vi.fn() };
});
const spec: HomeWidgetSpec = { id: "host-overview", title: "Machine overview", template: "metric_grid", dataSource: { type: "host_metrics" }, deepLinkRoute: "", hostCollectIntervalSecs: 900, updatedAtMs: 1, staleAfterMs: 1000, builtIn: true, enabled: true };
const snapshot: HomeWidgetSnapshot = { specId: spec.id, title: spec.title, template: spec.template, items: [{ label: "Running", value: "2", status: null, progressPermille: null, sensitive: false }], deepLinkRoute: "", collectedAtMs: 1, staleAfterMs: 1000, error: null };
let connection: ConnectionState = "open";
const connectionListeners = new Set<() => void>();
const client = {
  getSnapshot: () => ({ connection }),
  subscribe: (listener: () => void) => { connectionListeners.add(listener); return () => connectionListeners.delete(listener); },
} as unknown as HostClient;
let root: ReturnType<typeof createRoot> | null = null;
async function flush() { for (let i = 0; i < 8; i += 1) await act(async () => { await Promise.resolve(); }); }
async function render() { const host = document.createElement("div"); document.body.append(host); root = createRoot(host); act(() => root!.render(createElement(HomeWidgetsCard, { client }))); await flush(); return host; }
afterEach(() => { act(() => root?.unmount()); document.body.innerHTML = ""; connection = "open"; connectionListeners.clear(); vi.clearAllMocks(); });

describe("HomeWidgetsCard", () => {
  it("shows one-line specs, details, live previews, Run now, and built-in disable instead of delete", async () => {
    let update: ((s: HomeWidgetSnapshot) => void) | undefined;
    vi.mocked(api.listHomeWidgets).mockResolvedValue({ ok: true, value: { specs: [spec], snapshots: [snapshot], available: true } });
    vi.mocked(api.subscribeHomeWidgets).mockImplementation((_c, _t, cb) => { update = cb.onSnapshot; return () => {}; });
    vi.mocked(api.runHomeWidgetNow).mockResolvedValue({ ok: true, value: snapshot });
    vi.mocked(api.upsertHomeWidgetSpec).mockResolvedValue({ ok: true, value: { ...spec, enabled: false } });
    const host = await render();
    expect(host.textContent).toContain("Machine overview"); expect(host.querySelector("[data-widget-details]")).toBeNull();
    const row = host.querySelector<HTMLButtonElement>("[data-widget-summary]")!; await act(async () => row.click()); await flush();
    expect(host.querySelector("[data-widget-details]")?.textContent).toContain("15 min");
    expect([...host.querySelectorAll("button")].some((b) => b.textContent === "Delete")).toBe(false);
    await act(async () => update?.({ ...snapshot, items: [{ ...snapshot.items[0]!, value: "3" }] })); await flush();
    expect(host.textContent).toContain("3");
    await act(async () => [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Run now")!.click()); await flush();
    expect(vi.mocked(api.runHomeWidgetNow)).toHaveBeenCalled();
  });
  it("adds a custom spec with local script explicitly enabled and validates its path", async () => {
    vi.mocked(api.listHomeWidgets).mockResolvedValue({ ok: true, value: { specs: [], snapshots: [], available: true } });
    vi.mocked(api.subscribeHomeWidgets).mockReturnValue(() => {});
    vi.mocked(api.upsertHomeWidgetSpec).mockResolvedValue({ ok: true, value: { ...spec, id: "custom-1", builtIn: false } });
    const host = await render();
    await act(async () => [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Add widget")!.click()); await flush();
    expect(host.querySelector("[data-widget-script-path]")).toBeNull();
    await act(async () => host.querySelector<HTMLInputElement>("[data-widget-local-script]")!.click()); await flush();
    const path = host.querySelector<HTMLInputElement>("[data-widget-script-path]")!;
    const save = [...host.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Save widget")!;
    expect(save.disabled).toBe(true);
    await act(async () => { Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set?.call(path, "~/check.sh"); path.dispatchEvent(new Event("input", { bubbles: true })); }); await flush();
    expect(save.disabled).toBe(false);
    await act(async () => save.click()); await flush();
    expect(vi.mocked(api.upsertHomeWidgetSpec).mock.calls[0]?.[1]).toMatchObject({ dataSource: { type: "local_check_script", scriptPath: "~/check.sh" }, deepLinkRoute: "" });
  });
  it("re-lists and resubscribes after widgets_resync and reconnect", async () => {
    const subscriptions: Parameters<typeof api.subscribeHomeWidgets>[2][] = [];
    const stops: ReturnType<typeof vi.fn>[] = [];
    vi.mocked(api.listHomeWidgets).mockResolvedValue({ ok: true, value: { specs: [spec], snapshots: [snapshot], available: true } });
    vi.mocked(api.subscribeHomeWidgets).mockImplementation((_c, _t, callbacks) => {
      subscriptions.push(callbacks);
      const stop = vi.fn(); stops.push(stop); return stop;
    });
    await render();
    expect(vi.mocked(api.listHomeWidgets)).toHaveBeenCalledTimes(1);
    expect(vi.mocked(api.subscribeHomeWidgets)).toHaveBeenCalledTimes(1);
    await act(async () => subscriptions[0]!.onError?.("widgets_resync", "lag")); await flush();
    expect(vi.mocked(api.listHomeWidgets)).toHaveBeenCalledTimes(2);
    expect(vi.mocked(api.subscribeHomeWidgets)).toHaveBeenCalledTimes(2);
    expect(stops[0]).toHaveBeenCalledTimes(1);
    await act(async () => { connection = "closed"; for (const listener of connectionListeners) listener(); });
    await act(async () => { connection = "open"; for (const listener of connectionListeners) listener(); }); await flush();
    expect(vi.mocked(api.listHomeWidgets)).toHaveBeenCalledTimes(3);
    expect(vi.mocked(api.subscribeHomeWidgets)).toHaveBeenCalledTimes(3);
  });
  it("explains widgets_unavailable without raw host details", async () => {
    vi.mocked(api.listHomeWidgets).mockResolvedValue({ ok: false, code: "unavailable", reason: "widgets_unavailable", message: "internal", retryable: true });
    const host = await render(); expect(host.textContent).toContain("Home screen widgets are not available");
  });
});
