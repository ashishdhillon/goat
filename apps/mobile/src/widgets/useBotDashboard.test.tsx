import type { HomeWidgetsResult } from "@goat2/contracts-rs";
import { AsyncResult, Atom } from "effect/reactivity";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { beforeEach, describe, expect, it, vi } from "vite-plus/test";

import { dashboardResult } from "./botDashboardSnapshot.test";
import type { BotDashboardSnapshot } from "./botDashboardSnapshot";
import {
  activeBotDashboardBotIds,
  createBotDashboardController,
  HOME_WIDGET_REFRESH_INTERVAL,
} from "./useBotDashboard";

const mocks = vi.hoisted(() => ({
  publish: vi.fn((_snapshot: BotDashboardSnapshot) => Promise.resolve()),
  clear: vi.fn(() => Promise.resolve()),
}));

describe("bot dashboard invalidation", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  function controller() {
    return createBotDashboardController({
      now: () => 10_000,
      publish: mocks.publish,
      clear: mocks.clear,
    });
  }

  it("drops an unpaired environment and ignores its late answer", async () => {
    const store = controller();
    await store.syncEnvironments([{ environmentId: "env-a", connected: true }]);
    await store.setResult("env-a", dashboardResult());
    expect(mocks.publish).toHaveBeenCalledTimes(1);
    const initialClears = mocks.clear.mock.calls.length;
    await store.syncEnvironments([]);
    expect(mocks.clear).toHaveBeenCalledTimes(initialClears + 1);
    await store.setResult("env-a", dashboardResult());
    expect(mocks.publish).toHaveBeenCalledTimes(1);
    expect(mocks.clear).toHaveBeenCalledTimes(initialClears + 1);
  });

  it("clears a disconnected or signed-out environment even without a live connection", async () => {
    const store = controller();
    await store.syncEnvironments([{ environmentId: "env-a", connected: true }]);
    await store.setResult("env-a", dashboardResult());
    const initialClears = mocks.clear.mock.calls.length;
    await store.syncEnvironments([{ environmentId: "env-a", connected: false }]);
    expect(mocks.clear).toHaveBeenCalledTimes(initialClears + 1);
    await store.setPreference("full");
    expect(mocks.clear).toHaveBeenCalledTimes(initialClears + 2);
    expect(mocks.publish).toHaveBeenCalledTimes(1);
  });

  it("drops deleted or archived bot specs while retaining the host overview", async () => {
    expect(
      [
        ...activeBotDashboardBotIds([
          { botId: "active" },
          { botId: "deleted", state: "deleted" },
          { botId: "archived", archivedAt: "2026-12-19T00:00:00.000Z" },
        ]),
      ],
    ).toEqual(["active"]);
    const store = controller();
    await store.syncEnvironments([{ environmentId: "env-a", connected: true }]);
    await store.setResult("env-a", dashboardResult());
    await store.setRoster("env-a", new Set());
    const published = mocks.publish.mock.calls.at(-1)?.[0];
    expect(published?.widgets.map((widget) => widget.specId)).toEqual(["host-overview"]);
    expect(JSON.stringify(published)).not.toContain("Private launch plan");
  });

  it("re-strips and republishes on every privacy preference change", async () => {
    const store = controller();
    await store.syncEnvironments([{ environmentId: "env-a", connected: true }]);
    await store.setResult("env-a", dashboardResult());
    await store.setPreference("full");
    expect(mocks.publish.mock.calls.at(-1)?.[0]?.widgets[1]?.title).toContain("Scout");
    await store.setPreference("safe_generic");
    const latest = mocks.publish.mock.calls.at(-1)?.[0];
    expect(latest?.widgets[1]?.title).toBe("GOAT");
    expect(latest?.widgets[1]?.items[0]?.value).toBe("Hidden");
    expect(latest?.accessoryWidgets[1]?.items[0]?.value).toBe("Hidden");
  });

  it("clears on widgets_unavailable instead of retaining the previous snapshot", async () => {
    const store = controller();
    await store.syncEnvironments([{ environmentId: "env-a", connected: true }]);
    await store.setResult("env-a", dashboardResult());
    const unavailable: HomeWidgetsResult = { available: false, specs: [], snapshots: [] };
    const initialClears = mocks.clear.mock.calls.length;
    await store.setResult("env-a", unavailable);
    expect(mocks.clear).toHaveBeenCalledTimes(initialClears + 1);
    expect(mocks.publish).toHaveBeenCalledTimes(1);
  });
});

const appFixture = vi.hoisted(() => ({
  active: false,
  listeners: new Set<() => void>(),
  refresh: vi.fn(),
}));

vi.mock("react-native", () => ({
  AppState: {
    get currentState() {
      return appFixture.active ? "active" : "background";
    },
    addEventListener: (_event: string, listener: () => void) => {
      appFixture.listeners.add(listener);
      return { remove: () => appFixture.listeners.delete(listener) };
    },
  },
}));
vi.mock("../state/atom-registry", async () => {
  const { AtomRegistry } = await import("effect/reactivity");
  return { appAtomRegistry: AtomRegistry.make() };
});
vi.mock("../state/presentation", async () => {
  const { Atom } = await import("effect/reactivity");
  return {
    environmentPresentations: { presentationsAtom: Atom.make(new Map()).pipe(Atom.keepAlive) },
  };
});
vi.mock("../state/channels", async () => {
  const { AsyncResult, Atom } = await import("effect/reactivity");
  return {
    channelEnvironment: {
      listBots: vi.fn(() => Atom.make(AsyncResult.initial()).pipe(Atom.keepAlive)),
    },
  };
});
vi.mock("../state/preferences", async () => {
  const { AsyncResult, Atom } = await import("effect/reactivity");
  return { mobilePreferencesAtom: Atom.make(AsyncResult.success({})).pipe(Atom.keepAlive) };
});
vi.mock("../connection/runtime", () => ({ connectionAtomRuntime: {} }));
vi.mock("../state/use-atom-command", () => ({ useAtomCommand: () => appFixture.refresh }));
vi.mock("./publishBotDashboardWidget", () => ({
  publishBotDashboardWidget: mocks.publish,
  clearBotDashboardWidget: mocks.clear,
}));

import { appAtomRegistry } from "../state/atom-registry";
import { environmentPresentations } from "../state/presentation";
import { useBotDashboard } from "./useBotDashboard";

describe("useBotDashboard refresh scheduling", () => {
  beforeEach(() => {
    appFixture.active = false;
    appFixture.listeners.clear();
    appFixture.refresh.mockReset();
    appFixture.refresh.mockImplementation(() =>
      Promise.resolve(AsyncResult.success({ available: false, specs: [], snapshots: [] })),
    );
    appAtomRegistry.reset();
    vi.useRealTimers();
  });

  it("lists connected environments on activation and every fifteen minutes", async () => {
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
    vi.useFakeTimers();
    appFixture.active = true;
    const presentations = environmentPresentations.presentationsAtom as unknown as Atom.Writable<
      Map<string, { connection: { phase: string } }>
    >;
    appAtomRegistry.set(presentations, new Map([["env-a", { connection: { phase: "connected" } }]]));
    function Coordinator() {
      useBotDashboard();
      return null;
    }
    const root = createRoot(document.createElement("div"));
    try {
      await act(async () => root.render(<Coordinator />));
      expect(appFixture.refresh).toHaveBeenCalledWith({ environmentId: "env-a", input: {} });
      expect(appFixture.refresh).toHaveBeenCalledTimes(1);
      await act(async () => vi.advanceTimersByTime(HOME_WIDGET_REFRESH_INTERVAL));
      expect(appFixture.refresh).toHaveBeenCalledTimes(2);
      appFixture.active = false;
      await act(async () => {
        for (const listener of appFixture.listeners) listener();
      });
      await act(async () => vi.advanceTimersByTime(HOME_WIDGET_REFRESH_INTERVAL));
      expect(appFixture.refresh).toHaveBeenCalledTimes(2);
      expect(vi.getTimerCount()).toBe(0);
    } finally {
      await act(async () => root.unmount());
      expect(appFixture.listeners.size).toBe(0);
      vi.useRealTimers();
    }
  });
});
// @vitest-environment jsdom

