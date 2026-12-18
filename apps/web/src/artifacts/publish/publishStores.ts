// Host-backed external stores for artifact publishing and home widgets. Reads and frame subscriptions start from
// useSyncExternalStore's subscribe callback, so these views need no React effects.
import type {
  ArtifactPublishReviewChallenge,
  ArtifactPublishVisibility,
  HomeWidgetSnapshot,
  HomeWidgetSpec,
  HomeWidgetsResult,
  PublishedAppsResult,
} from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import {
  listHomeWidgets,
  listPublishedApps,
  scanArtifactForPublish,
  subscribeHomeWidgets,
  watchPublishedApps,
  type PublishAnswer,
} from "./publishApi.ts";

export type PublishFailure = Extract<PublishAnswer<unknown>, { ok: false }>;

export interface PublishStore<S> {
  readonly subscribe: (listener: () => void) => () => void;
  readonly getSnapshot: () => S;
  readonly refresh: () => void;
  readonly update: (recipe: (current: S) => S) => void;
}

interface ActiveStore {
  readonly refresh: () => void;
  readonly stop: () => void;
}

function createStore<S>(
  initial: S,
  start: (emit: (next: S) => void, update: (recipe: (current: S) => S) => void) => ActiveStore,
): PublishStore<S> {
  let snapshot = initial;
  let active: ActiveStore | null = null;
  let generation = 0;
  const listeners = new Set<() => void>();
  const emit = (next: S) => {
    snapshot = next;
    for (const listener of listeners) listener();
  };
  return {
    subscribe(listener) {
      listeners.add(listener);
      if (active === null) {
        const own = ++generation;
        active = start(
          (next) => {
            if (own === generation) emit(next);
          },
          (recipe) => {
            if (own === generation) emit(recipe(snapshot));
          },
        );
      }
      return () => {
        listeners.delete(listener);
        if (listeners.size === 0) {
          generation += 1;
          active?.stop();
          active = null;
          snapshot = initial;
        }
      };
    },
    getSnapshot: () => snapshot,
    refresh: () => active?.refresh(),
    update: (recipe) => {
      if (active !== null) emit(recipe(snapshot));
    },
  };
}

function cachedStore<S>(
  cache: WeakMap<HostClient, Map<string, PublishStore<S>>>,
  client: HostClient,
  key: string,
  create: () => PublishStore<S>,
): PublishStore<S> {
  let entries = cache.get(client);
  if (!entries) {
    entries = new Map();
    cache.set(client, entries);
  }
  let store = entries.get(key);
  if (!store) {
    store = create();
    entries.set(key, store);
  }
  return store;
}

const objectIds = new WeakMap<object, number>();
let nextObjectId = 1;
function objectId(value: object): number {
  let id = objectIds.get(value);
  if (id === undefined) {
    id = nextObjectId;
    nextObjectId += 1;
    objectIds.set(value, id);
  }
  return id;
}

const availabilityStores = new WeakMap<HostClient, Map<string, PublishStore<boolean | null>>>();

export function publishAvailabilityStore(client: HostClient, artifactId: string): PublishStore<boolean | null> {
  return cachedStore(availabilityStores, client, artifactId, () => createStore<boolean | null>(null, (emit) => {
    let sequence = 0;
    let connection = client.getSnapshot().connection;
    const load = () => {
      const own = ++sequence;
      void listPublishedApps(client, artifactId).then((answer) => {
        if (own === sequence) emit(answer.ok ? answer.value.configured : null);
      });
    };
    const unsubscribe = client.subscribe(() => {
      const next = client.getSnapshot().connection;
      if (next === connection) return;
      connection = next;
      load();
    });
    load();
    return {
      refresh: load,
      stop: () => {
        sequence += 1;
        unsubscribe();
      },
    };
  }));
}

export interface PublishedAppsSnapshot {
  readonly result: PublishedAppsResult | null;
  readonly error: string | null;
}

const INITIAL_PUBLISHED_APPS: PublishedAppsSnapshot = { result: null, error: null };
const publishedAppsStores = new WeakMap<HostClient, Map<string, PublishStore<PublishedAppsSnapshot>>>();

export function publishedAppsStore(
  client: HostClient,
  transport: Parameters<typeof watchPublishedApps>[1],
  artifactId: string | undefined,
): PublishStore<PublishedAppsSnapshot> {
  const key = `${artifactId ?? "*"}:${objectId(transport ?? client)}`;
  return cachedStore(publishedAppsStores, client, key, () => createStore(INITIAL_PUBLISHED_APPS, (_emit, update) => {
    let sequence = 0;
    const load = () => {
      const own = ++sequence;
      void listPublishedApps(client, artifactId).then((answer) => {
        if (own !== sequence) return;
        update((current) => answer.ok
          ? { result: answer.value, error: null }
          : { ...current, error: answer.message });
      });
    };
    const stop = watchPublishedApps(client, transport, load);
    load();
    return {
      refresh: load,
      stop: () => {
        sequence += 1;
        stop?.();
      },
    };
  }));
}

export interface HomeWidgetsSnapshot {
  readonly specs: readonly HomeWidgetSpec[];
  readonly snapshots: ReadonlyMap<string, HomeWidgetSnapshot>;
  readonly loaded: boolean;
  readonly unavailable: boolean;
  readonly error: string | null;
}

const INITIAL_HOME_WIDGETS: HomeWidgetsSnapshot = {
  specs: [],
  snapshots: new Map(),
  loaded: false,
  unavailable: false,
  error: null,
};
const homeWidgetsStores = new WeakMap<HostClient, Map<string, PublishStore<HomeWidgetsSnapshot>>>();

function unavailableHomeWidgets(current: HomeWidgetsSnapshot): HomeWidgetsSnapshot {
  return { ...current, specs: [], snapshots: new Map(), unavailable: true };
}

function loadedHomeWidgets(answer: PublishAnswer<HomeWidgetsResult>): HomeWidgetsSnapshot {
  if (answer.ok && answer.value.available) {
    return {
      specs: answer.value.specs,
      snapshots: new Map(answer.value.snapshots.map((snapshot) => [snapshot.specId, snapshot])),
      loaded: true,
      unavailable: false,
      error: null,
    };
  }
  if ((answer.ok && !answer.value.available) || (!answer.ok && answer.reason === "widgets_unavailable")) {
    return { ...INITIAL_HOME_WIDGETS, loaded: true, unavailable: true };
  }
  return {
    ...INITIAL_HOME_WIDGETS,
    loaded: true,
    error: answer.ok ? null : answer.message,
  };
}

export function homeWidgetsStore(
  client: HostClient,
  transport: Parameters<typeof subscribeHomeWidgets>[1],
): PublishStore<HomeWidgetsSnapshot> {
  return cachedStore(homeWidgetsStores, client, String(objectId(transport ?? client)), () => createStore(INITIAL_HOME_WIDGETS, (_emit, update) => {
    let sequence = 0;
    let subscription = 0;
    let stopped = false;
    let stopSubscription: (() => void) | null = null;
    let connection = client.getSnapshot().connection;
    const load = () => {
      const own = ++sequence;
      void listHomeWidgets(client).then((answer) => {
        if (own === sequence) update(() => loadedHomeWidgets(answer));
      });
    };
    const subscribe = () => {
      if (stopped) return;
      subscription += 1;
      stopSubscription?.();
      stopSubscription = null;
      const own = subscription;
      const nextStop = subscribeHomeWidgets(client, transport, {
        onSnapshot: (widget) => update((current) => ({
          ...current,
          snapshots: new Map(current.snapshots).set(widget.specId, widget),
        })),
        onError: (code) => {
          if (code === "widgets_unavailable") update(unavailableHomeWidgets);
          if (code === "widgets_resync" && own === subscription) {
            load();
            subscribe();
          }
        },
      });
      if (!stopped && own === subscription) stopSubscription = nextStop;
      else nextStop();
    };
    const unsubscribeConnection = client.subscribe(() => {
      const next = client.getSnapshot().connection;
      if (next === connection) return;
      connection = next;
      if (next === "open") {
        load();
        subscribe();
      }
    });
    subscribe();
    load();
    return {
      refresh: load,
      stop: () => {
        stopped = true;
        sequence += 1;
        subscription += 1;
        stopSubscription?.();
        stopSubscription = null;
        unsubscribeConnection();
      },
    };
  }));
}

export interface PublishScanSnapshot {
  readonly challenge: ArtifactPublishReviewChallenge | null;
  readonly loading: boolean;
  readonly error: PublishFailure | null;
}

const LOADING_SCAN: PublishScanSnapshot = { challenge: null, loading: true, error: null };
export const INACTIVE_PUBLISH_SCAN: PublishScanSnapshot = { challenge: null, loading: false, error: null };
const publishScanStores = new WeakMap<HostClient, Map<string, PublishStore<PublishScanSnapshot>>>();

export function publishScanStore(
  client: HostClient,
  artifactId: string,
  version: number,
  visibility: ArtifactPublishVisibility,
  days: number,
): PublishStore<PublishScanSnapshot> {
  const key = `${artifactId}:${version}:${visibility}:${days}`;
  return cachedStore(publishScanStores, client, key, () => createStore(LOADING_SCAN, (emit) => {
    let sequence = 0;
    const load = () => {
      const own = ++sequence;
      emit(LOADING_SCAN);
      void scanArtifactForPublish(client, { artifactId, version, visibility, ttlMs: days * 86_400_000 }).then((answer) => {
        if (own !== sequence) return;
        emit(answer.ok
          ? { challenge: answer.value, loading: false, error: null }
          : { challenge: null, loading: false, error: answer });
      });
    };
    load();
    return {
      refresh: load,
      stop: () => {
        sequence += 1;
      },
    };
  }));
}
