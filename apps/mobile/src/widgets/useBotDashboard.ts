import type { EnvironmentId } from "@goat2/contracts";
import type { HomeWidgetsResult } from "@goat2/contracts-rs";
import { createHomeWidgetsListCommand } from "@goat2/client-runtime/goat2/home-widgets";
import { AsyncResult } from "effect/reactivity";
import { useEffect, useMemo } from "react";
import { AppState } from "react-native";

import { connectionAtomRuntime } from "../connection/runtime";
import { appAtomRegistry } from "../state/atom-registry";
import { channelEnvironment } from "../state/channels";
import { environmentPresentations } from "../state/presentation";
import { mobilePreferencesAtom } from "../state/preferences";
import { useAtomCommand } from "../state/use-atom-command";
import {
  buildBotDashboardSnapshot,
  normalizeBotDashboardLockScreenPreview,
  type BotDashboardSnapshot,
} from "./botDashboardSnapshot";
import {
  clearBotDashboardWidget,
  publishBotDashboardWidget,
} from "./publishBotDashboardWidget";
import type { WidgetTheme } from "./widgetTheme";

export const HOME_WIDGET_REFRESH_INTERVAL = 15 * 60_000;

interface ConnectedEnvironment {
  readonly environmentId: string;
  readonly connected: boolean;
}

interface RosterBot {
  readonly botId: string;
  readonly state?: "active" | "deleted";
  readonly archivedAt?: unknown;
}

export function activeBotDashboardBotIds(bots: ReadonlyArray<RosterBot>): Set<string> {
  return new Set(
    bots
      .filter(
        (bot) => bot.state !== "deleted" &&
          !("archivedAt" in bot && typeof bot.archivedAt === "string"),
      )
      .map((bot) => bot.botId),
  );
}

interface BotDashboardControllerDependencies {
  readonly now: () => number;
  readonly publish: (snapshot: BotDashboardSnapshot) => void | Promise<void>;
  readonly clear: () => void | Promise<void>;
}

function filterRoster(result: HomeWidgetsResult, roster: ReadonlySet<string>): HomeWidgetsResult {
  const keep = (specId: string) => !specId.startsWith("bot-") || roster.has(specId.slice(4));
  return {
    ...result,
    specs: result.specs.filter((spec) => keep(spec.id)),
    snapshots: result.snapshots.filter((snapshot) => keep(snapshot.specId)),
  };
}

/** Owns raw in-memory results and publishes only stripped projections, in invocation order. */
export function createBotDashboardController(dependencies: BotDashboardControllerDependencies) {
  const connected = new Set<string>();
  const results = new Map<string, HomeWidgetsResult>();
  const rosters = new Map<string, ReadonlySet<string>>();
  let lockScreenPreview: unknown;
  let theme: WidgetTheme | undefined;
  let publication = Promise.resolve();

  const snapshot = () =>
    buildBotDashboardSnapshot({
      sources: [...results].map(([environmentId, result]) => ({ environmentId, result })),
      nowMs: dependencies.now(),
      lockScreenPreview,
      ...(theme === undefined ? {} : { theme }),
    });
  const republish = () => {
    const run = () => {
      const next = snapshot();
      return next.widgets.length === 0
        ? Promise.resolve(dependencies.clear())
        : Promise.resolve(dependencies.publish(next));
    };
    const result = publication.then(run, run);
    publication = result.then(
      () => undefined,
      () => undefined,
    );
    return result;
  };

  return {
    connectedEnvironments: () => [...connected],
    syncEnvironments(environments: ReadonlyArray<ConnectedEnvironment>) {
      const next = new Set(
        environments.filter((environment) => environment.connected).map((environment) => environment.environmentId),
      );
      let changed =
        next.size !== connected.size || [...next].some((environmentId) => !connected.has(environmentId));
      connected.clear();
      for (const environmentId of next) connected.add(environmentId);
      for (const environmentId of results.keys()) {
        if (!connected.has(environmentId)) {
          results.delete(environmentId);
          changed = true;
        }
      }
      for (const environmentId of rosters.keys()) {
        if (!connected.has(environmentId)) rosters.delete(environmentId);
      }
      return changed ? republish() : Promise.resolve();
    },
    setResult(environmentId: string, result: HomeWidgetsResult) {
      if (!connected.has(environmentId)) return Promise.resolve();
      if (!result.available) {
        results.delete(environmentId);
      } else {
        const roster = rosters.get(environmentId);
        results.set(environmentId, roster === undefined ? result : filterRoster(result, roster));
      }
      return republish();
    },
    setRoster(environmentId: string, botIds: ReadonlySet<string>) {
      if (!connected.has(environmentId)) return Promise.resolve();
      rosters.set(environmentId, botIds);
      const current = results.get(environmentId);
      if (current !== undefined) results.set(environmentId, filterRoster(current, botIds));
      return republish();
    },
    setPreference(value: unknown) {
      const previous = normalizeBotDashboardLockScreenPreview(lockScreenPreview);
      lockScreenPreview = value;
      return previous === normalizeBotDashboardLockScreenPreview(value)
        ? Promise.resolve()
        : republish();
    },
    setTheme(value: WidgetTheme | undefined) {
      if (theme === value) return Promise.resolve();
      theme = value;
      return republish();
    },
  };
}

const listHomeWidgets = createHomeWidgetsListCommand(connectionAtomRuntime);
const unavailable = (): HomeWidgetsResult => ({ available: false, specs: [], snapshots: [] });

function report(error: unknown) {
  console.warn("Could not update bot dashboard widget", error);
}

export function useBotDashboard() {
  const refreshCommand = useAtomCommand(listHomeWidgets, { reportFailure: false });
  const controller = useMemo(
    () =>
      createBotDashboardController({
        now: Date.now,
        publish: publishBotDashboardWidget,
        clear: clearBotDashboardWidget,
      }),
    [],
  );

  useEffect(() => {
    let mounted = true;
    let timer: ReturnType<typeof setInterval> | undefined;
    const pending = new Map<string, Promise<void>>();
    const rosterStops = new Map<string, () => void>();

    const refresh = (environmentId: string) => {
      if (!mounted || AppState.currentState !== "active" || pending.has(environmentId)) return;
      const task = Promise.resolve(
        refreshCommand({ environmentId: environmentId as EnvironmentId, input: {} }),
      )
        .then((result) => {
          if (!mounted) return;
          const value = AsyncResult.isSuccess(result) ? result.value : unavailable();
          return controller.setResult(environmentId, value).catch(report);
        })
        .catch(() => {
          if (mounted) return controller.setResult(environmentId, unavailable()).catch(report);
        })
        .finally(() => pending.delete(environmentId));
      pending.set(environmentId, task);
    };

    const reconcileRosterReads = () => {
      const current = new Set(controller.connectedEnvironments());
      for (const [environmentId, stop] of rosterStops) {
        if (!current.has(environmentId)) {
          stop();
          rosterStops.delete(environmentId);
        }
      }
      for (const environmentId of current) {
        if (rosterStops.has(environmentId)) continue;
        const atom = channelEnvironment.listBots({
          environmentId: environmentId as EnvironmentId,
          input: {},
        });
        const release = appAtomRegistry.mount(atom);
        const unsubscribe = appAtomRegistry.subscribe(
          atom,
          (result) => {
            if (!mounted || !AsyncResult.isSuccess(result)) return;
            void controller
              .setRoster(environmentId, activeBotDashboardBotIds(result.value.bots))
              .catch(report);
          },
          { immediate: true },
        );
        rosterStops.set(environmentId, () => {
          unsubscribe();
          release();
        });
      }
    };

    const sync = () => {
      if (!mounted) return;
      const before = new Set(controller.connectedEnvironments());
      const environments = [
        ...appAtomRegistry.get(environmentPresentations.presentationsAtom),
      ].map(([environmentId, presentation]) => ({
        environmentId: String(environmentId),
        connected: presentation.connection.phase === "connected",
      }));
      void controller.syncEnvironments(environments).catch(report);
      reconcileRosterReads();
      for (const environmentId of controller.connectedEnvironments()) {
        if (!before.has(environmentId)) refresh(environmentId);
      }
    };
    const refreshAll = () => {
      sync();
      for (const environmentId of controller.connectedEnvironments()) refresh(environmentId);
    };
    const updateActivity = () => {
      if (timer !== undefined) clearInterval(timer);
      timer = undefined;
      if (!mounted || AppState.currentState !== "active") return;
      refreshAll();
      timer = setInterval(refreshAll, HOME_WIDGET_REFRESH_INTERVAL);
    };

    const unsubscribeEnvironments = appAtomRegistry.subscribe(
      environmentPresentations.presentationsAtom,
      sync,
      { immediate: false },
    );
    const unsubscribePreferences = appAtomRegistry.subscribe(
      mobilePreferencesAtom,
      (result) => {
        const preferences = AsyncResult.isSuccess(result)
          ? (result.value as Readonly<Record<string, unknown>>)
          : undefined;
        void controller.setPreference(preferences?.goatBotLockScreenPreview).catch(report);
      },
      { immediate: true },
    );
    const appStateSubscription = AppState.addEventListener("change", updateActivity);
    sync();
    updateActivity();
    return () => {
      mounted = false;
      if (timer !== undefined) clearInterval(timer);
      unsubscribeEnvironments();
      unsubscribePreferences();
      appStateSubscription.remove();
      for (const stop of rosterStops.values()) stop();
      rosterStops.clear();
      pending.clear();
    };
  }, [controller, refreshCommand]);

  return controller;
}
