import { useEffect, useRef, useState } from "react";
import { useLatestRef } from "../../lib/useLatest.ts";
import { useOptionalHostClient } from "../../host/HostProvider.tsx";
import { useWebLocale } from "../../i18n/index.ts";
import { getRoutinesCopy } from "./copy.ts";
import { createHostRoutinesStore } from "./hostAdapter.ts";
import type { RoutineStarterTemplate } from "./starterTemplates.ts";
import {
  filterRoutines,
  summarizeRoutines,
  type CreateRoutineInput,
  type RoutineEntry,
  type RoutinesListResult,
  type RoutinesMutationResult,
  type RoutinesStorePort,
  type RoutineStatusFilter,
  type RoutineSummaryCounts,
  type UpdateRoutineInput,
  type WebhookDeliveriesListResult,
} from "./types.ts";
import {
  maskWebhookSecret,
  type WebhookDeliveryRecord,
  type WebhookSecretRotateResult,
  type WebhookTestEventResult,
} from "./webhookPresets.ts";

/** How often an open Routines page lists its routines again while one shows Running (#5704): the host sends no
 * routine frame, so a run that ends is seen only by asking. */
export const ROUTINE_RUNNING_REFRESH_MS = 5_000;

export type RoutinesLoadState =
  | { readonly kind: "loading" }
  | { readonly kind: "ready"; readonly routines: readonly RoutineEntry[]; readonly timeZone?: string | null }
  | { readonly kind: "disconnected"; readonly message?: string }
  | { readonly kind: "unavailable"; readonly message?: string }
  | { readonly kind: "error"; readonly message?: string };

export interface UseRoutinesControllerOptions {
  readonly store?: RoutinesStorePort;
  readonly draftBotThreadId?: string | null;
  readonly onDraftDone?: () => void;
  /** When true (top-level RoutinesMode), creating a routine selects it in the sidebar/detail view. */
  readonly selectOnCreate?: boolean;
}

export interface RoutinesController {
  readonly loadState: RoutinesLoadState;
  readonly routines: readonly RoutineEntry[];
  readonly filteredRoutines: readonly RoutineEntry[];
  readonly summary: RoutineSummaryCounts;
  readonly statusFilter: RoutineStatusFilter;
  readonly searchQuery: string;
  readonly selectedRoutineId: string | null;
  readonly selectedRoutine: RoutineEntry | null;
  readonly createOpen: boolean;
  readonly selectedTemplate: RoutineStarterTemplate | null;
  readonly canCreate: boolean;
  readonly statusNotice: string | null;
  readonly setStatusFilter: (next: RoutineStatusFilter) => void;
  readonly setSearchQuery: (next: string) => void;
  readonly selectRoutine: (id: string | null) => void;
  readonly openCreate: () => void;
  readonly openCreateWithTemplate: (template: RoutineStarterTemplate) => void;
  readonly closeCreate: () => void;
  readonly toggleCreate: () => void;
  readonly clearFilters: () => void;
  readonly retry: () => void;
  readonly setStatusNotice: (next: string | null) => void;
  readonly handleCreateRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly handleChangeBot: (id: string, input: UpdateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly handleToggleEnabled: (id: string, enabled: boolean) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly handleRunNow: (id: string) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly handleDelete: (id: string) => Promise<RoutinesMutationResult>;
  readonly handleRotateWebhookSecret: (
    id: string,
  ) => Promise<RoutinesMutationResult<WebhookSecretRotateResult>>;
  readonly handleToggleCaptureMode: (
    id: string,
    captureMode: boolean,
  ) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly handleSendWebhookTestEvent: (
    id: string,
  ) => Promise<RoutinesMutationResult<WebhookTestEventResult>>;
  readonly handleListWebhookDeliveries: (
    id: string,
    limit?: number,
  ) => Promise<WebhookDeliveriesListResult>;
  readonly handleReplayWebhookDelivery: (
    id: string,
    deliveryId: string,
  ) => Promise<RoutinesMutationResult<WebhookDeliveryRecord>>;
}

export function useRoutinesController({
  store,
  draftBotThreadId = null,
  onDraftDone,
  selectOnCreate = false,
}: UseRoutinesControllerOptions = {}): RoutinesController {
  const locale = useWebLocale();
  const copy = getRoutinesCopy(locale);
  const hostClient = useOptionalHostClient();

  const [loadState, setLoadState] = useState<RoutinesLoadState>({ kind: "loading" });
  const [reloadNonce, setReloadNonce] = useState(0);
  const [statusFilter, setStatusFilterState] = useState<RoutineStatusFilter>("active");
  const [searchQuery, setSearchQueryState] = useState("");
  const [selectedRoutineId, setSelectedRoutineId] = useState<string | null>(null);
  const [createOpen, setCreateOpen] = useState(draftBotThreadId !== null);
  const [selectedTemplate, setSelectedTemplate] = useState<RoutineStarterTemplate | null>(null);
  const [statusNotice, setStatusNotice] = useState<string | null>(null);

  // The draft's bot can resolve after mount (reload restores Routines before bots load): open the form bound to it.
  const [seenDraft, setSeenDraft] = useState(draftBotThreadId);
  if (seenDraft !== draftBotThreadId) {
    setSeenDraft(draftBotThreadId);
    if (draftBotThreadId !== null) {
      setSelectedTemplate(null);
      setCreateOpen(true);
    }
  }

  const closeCreate = () => {
    setCreateOpen(false);
    setSelectedTemplate(null);
    if (draftBotThreadId !== null) onDraftDone?.();
  };

  const openCreate = () => {
    setStatusNotice(null);
    setSelectedTemplate(null);
    setCreateOpen(true);
  };

  const openCreateWithTemplate = (template: RoutineStarterTemplate) => {
    setStatusNotice(null);
    setSelectedTemplate(template);
    setCreateOpen(true);
  };

  const toggleCreate = () => {
    setStatusNotice(null);
    if (createOpen) closeCreate();
    else openCreate();
  };

  const activeStore = store ?? createHostRoutinesStore(hostClient);
  // Moves at the start and the end of every create, update, toggle, run and delete: a refresh that was out across
  // either point answers with routines older than that mutation's, so it is dropped (#5704).
  const mutationGeneration = useRef(0);
  const mutate = <T>(run: () => Promise<T>): Promise<T> => {
    mutationGeneration.current += 1;
    const pending = run();
    const settled = () => {
      mutationGeneration.current += 1;
    };
    // Registered before the caller awaits, so the generation moves before the caller applies its answer.
    pending.then(settled, settled);
    return pending;
  };
  const hasRunning = useLatestRef(
    loadState.kind === "ready" &&
      loadState.routines.some(
        (item) =>
          item.lastRunStatus === "running" ||
          (item.schedule.type === "webhook" && item.schedule.captureMode === true),
      ),
  );
  // Survives card unmount/remount so switching away and back cannot double-fire in-flight webhook mutations.
  const inFlightWebhookRef = useRef<Map<string, Promise<unknown>>>(new Map());
  // Scoped one-time credentials returned by create/rotate so polling refreshes during Capture Mode do not wipe
  // copyable secrets until replaced by a newer rotation, a different URL/preview, deletion, or unmount.
  const transientCredentialsRef = useRef<
    Map<
      string,
      {
        readonly secret: string | null;
        readonly bearerToken: string | null;
        readonly secretPreview: string | null;
        readonly webhookUrl: string | null;
      }
    >
  >(new Map());
  const hydrateTransientCredentials = (items: readonly RoutineEntry[]): readonly RoutineEntry[] => {
    if (transientCredentialsRef.current.size === 0) return items;
    const activeIds = new Set(items.map((item) => item.id));
    for (const storedId of transientCredentialsRef.current.keys()) {
      if (!activeIds.has(storedId)) transientCredentialsRef.current.delete(storedId);
    }
    return items.map((item) => {
      if (item.schedule.type !== "webhook") {
        transientCredentialsRef.current.delete(item.id);
        return item;
      }
      const saved = transientCredentialsRef.current.get(item.id);
      if (!saved) return item;
      // If the server now reports a different URL or secretPreview (or a fresh plaintext credential),
      // the stored transient secret is obsolete and must be cleared.
      const urlChanged =
        saved.webhookUrl !== null &&
        item.schedule.webhookUrl !== undefined &&
        item.schedule.webhookUrl !== null &&
        item.schedule.webhookUrl !== saved.webhookUrl;
      const previewChanged =
        saved.secretPreview !== null &&
        item.schedule.secretPreview !== undefined &&
        item.schedule.secretPreview !== null &&
        item.schedule.secretPreview !== saved.secretPreview;
      const serverReplacedSecret =
        typeof item.schedule.secret === "string" && item.schedule.secret !== saved.secret;
      if (urlChanged || previewChanged || serverReplacedSecret) {
        transientCredentialsRef.current.delete(item.id);
        return item;
      }
      return {
        ...item,
        schedule: {
          ...item.schedule,
          ...(item.schedule.secret == null && saved.secret !== null ? { secret: saved.secret } : {}),
          ...(item.schedule.bearerToken == null && saved.bearerToken !== null
            ? { bearerToken: saved.bearerToken }
            : {}),
          ...(item.schedule.secretPreview == null && saved.secretPreview !== null
            ? { secretPreview: saved.secretPreview }
            : {}),
        },
      };
    });
  };
  const dedupeWebhookMutation = <T,>(key: string, run: () => Promise<T>): Promise<T> => {
    const existing = inFlightWebhookRef.current.get(key);
    if (existing) return existing as Promise<T>;
    const pending = mutate(run);
    inFlightWebhookRef.current.set(key, pending);
    const clear = () => {
      if (inFlightWebhookRef.current.get(key) === pending) {
        inFlightWebhookRef.current.delete(key);
      }
    };
    pending.then(clear, clear);
    return pending;
  };

  // oxlint-disable-next-line goat/react-effect-budget -- loads scheduled routines from the injected or host store on mount and retry, and lists them again while one runs (#5704)
  useEffect(() => {
    let active = true;
    const resolvedStore = store ?? createHostRoutinesStore(hostClient);
    setLoadState({ kind: "loading" });
    void resolvedStore
      .listRoutines()
      .then((result) => {
        if (!active) return;
        if (result.ok) {
          setLoadState({
            kind: "ready",
            routines: hydrateTransientCredentials(result.routines),
            ...(result.timeZone ? { timeZone: result.timeZone } : {}),
          });
        } else {
          setLoadState({
            kind: result.kind,
            ...(result.message ? { message: result.message } : {}),
          });
        }
      })
      .catch((error: unknown) => {
        if (!active) return;
        const message = error instanceof Error ? error.message : undefined;
        setLoadState({ kind: "error", ...(message ? { message } : {}) });
      });
    // #5704: the host sends no routine frame, so while a listed routine runs the page asks again, one request at a time;
    // an answer that was out across a mutation is older than that mutation's and is dropped.
    let refreshing = false;
    const refresh = setInterval(() => {
      if (!hasRunning.current || refreshing) return;
      refreshing = true;
      const generation = mutationGeneration.current;
      const settle = (result: RoutinesListResult | null) => {
        refreshing = false;
        if (!active || !result?.ok || generation !== mutationGeneration.current) return;
        setLoadState((prev) =>
          prev.kind === "ready"
            ? {
                ...prev,
                routines: hydrateTransientCredentials(result.routines),
                ...(result.timeZone ? { timeZone: result.timeZone } : {}),
              }
            : prev,
        );
      };
      void resolvedStore.listRoutines().then(settle, () => settle(null));
    }, ROUTINE_RUNNING_REFRESH_MS);
    return () => {
      active = false;
      clearInterval(refresh);
      transientCredentialsRef.current.clear();
    };
  }, [store, hostClient, reloadNonce]);

  const handleCreateRoutine = async (
    input: CreateRoutineInput,
  ): Promise<RoutinesMutationResult<RoutineEntry>> => {
    const result = await mutate(() => activeStore.createRoutine(input));
    if (result.ok) {
      if (result.routine) {
        const created = result.routine;
        setLoadState((prev) =>
          prev.kind === "ready"
            ? {
                ...prev,
                routines: [created, ...prev.routines.filter((item) => item.id !== created.id)],
              }
            : { kind: "ready", routines: [created] },
        );
        if (!filterRoutines([created], statusFilter, searchQuery).length) {
          setSearchQueryState("");
          setStatusFilterState(created.enabled ? "active" : "paused");
        }
        if (selectOnCreate) {
          setSelectedRoutineId(created.id);
        }
      } else {
        setReloadNonce((n) => n + 1);
      }
      closeCreate();
      setStatusNotice(copy.statusCreated(input.title));
    }
    return result;
  };

  const handleChangeBot = async (
    id: string,
    input: UpdateRoutineInput,
  ): Promise<RoutinesMutationResult<RoutineEntry>> => {
    const result = await mutate(() => activeStore.updateRoutine(id, input));
    if (result.ok) {
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.map((item) => {
            if (item.id !== id) return item;
            return (
              result.routine ?? {
                ...item,
                ...(input.boundThreadId !== undefined ? { boundThreadId: input.boundThreadId } : {}),
                ...(input.notificationPolicy ? { notificationPolicy: input.notificationPolicy } : {}),
              }
            );
          }),
        };
      });
    }
    return result;
  };

  const handleToggleEnabled = async (
    id: string,
    enabled: boolean,
  ): Promise<RoutinesMutationResult<RoutineEntry>> => {
    const result = await mutate(() => activeStore.setRoutineEnabled(id, enabled));
    if (result.ok) {
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.map((item) => {
            if (item.id !== id) return item;
            return result.routine ?? { ...item, enabled };
          }),
        };
      });
    }
    return result;
  };

  const handleRunNow = async (id: string): Promise<RoutinesMutationResult<RoutineEntry>> => {
    const existing = loadState.kind === "ready" ? loadState.routines.find((item) => item.id === id) : undefined;
    const result = await mutate(() => activeStore.runRoutineNow(id));
    if (result.ok) {
      const startedTitle = result.routine?.title ?? existing?.title ?? id;
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.map((item) => {
            if (item.id !== id) return item;
            return result.routine ?? { ...item, lastRunStatus: "running" };
          }),
        };
      });
      setStatusNotice(copy.statusRunStarted(startedTitle));
    }
    return result;
  };

  const handleDelete = async (id: string): Promise<RoutinesMutationResult> => {
    const existing = loadState.kind === "ready" ? loadState.routines.find((item) => item.id === id) : undefined;
    const result = await mutate(() => activeStore.deleteRoutine(id));
    if (result.ok) {
      transientCredentialsRef.current.delete(id);
      const deletedTitle = existing?.title ?? id;
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.filter((item) => item.id !== id),
        };
      });
      if (selectedRoutineId === id) {
        setSelectedRoutineId(null);
      }
      setStatusNotice(copy.statusDeleted(deletedTitle));
    }
    return result;
  };

  const handleRotateWebhookSecret = async (
    id: string,
  ): Promise<RoutinesMutationResult<WebhookSecretRotateResult>> => {
    if (!activeStore.rotateWebhookSecret) {
      return { ok: false, message: copy.webhook.rotateError, code: "unavailable" };
    }
    const rotate = activeStore.rotateWebhookSecret;
    const result = await dedupeWebhookMutation(`rotate:${id}`, () => rotate(id));
    if (result.ok && result.routine) {
      const rotated = result.routine;
      const nextSecret = rotated.secret ?? null;
      const nextBearerToken = rotated.bearerToken ?? null;
      const nextPreview =
        rotated.secretPreview ?? (nextSecret ? maskWebhookSecret(nextSecret) : null);
      const existing =
        loadState.kind === "ready" ? loadState.routines.find((item) => item.id === id) : undefined;
      const existingUrl =
        existing?.schedule.type === "webhook" ? (existing.schedule.webhookUrl ?? null) : null;
      const nextUrl = rotated.webhookUrl ?? existingUrl;
      if (nextSecret !== null || nextBearerToken !== null) {
        transientCredentialsRef.current.set(id, {
          secret: nextSecret,
          bearerToken: nextBearerToken,
          secretPreview: nextPreview,
          webhookUrl: nextUrl,
        });
      } else {
        transientCredentialsRef.current.delete(id);
      }
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.map((item) => {
            if (item.id !== id || item.schedule.type !== "webhook") return item;
            return {
              ...item,
              schedule: {
                ...item.schedule,
                ...(rotated.webhookUrl ? { webhookUrl: rotated.webhookUrl } : {}),
                secret: nextSecret,
                secretPreview: nextPreview,
                bearerToken: nextBearerToken,
              },
            };
          }),
        };
      });
      setStatusNotice(copy.webhook.rotateSuccessNotice);
    }
    return result;
  };

  const handleToggleCaptureMode = async (
    id: string,
    captureMode: boolean,
  ): Promise<RoutinesMutationResult<RoutineEntry>> => {
    if (!activeStore.setWebhookCaptureMode) {
      return { ok: false, message: copy.webhook.captureModeError, code: "unavailable" };
    }
    const existing =
      loadState.kind === "ready" ? loadState.routines.find((item) => item.id === id) : undefined;
    const existingSchedule =
      existing?.schedule.type === "webhook" ? existing.schedule : undefined;
    const setCapture = activeStore.setWebhookCaptureMode;
    const result = await dedupeWebhookMutation(`capture:${id}`, () =>
      setCapture(id, captureMode, existingSchedule),
    );
    if (result.ok) {
      setLoadState((prev) => {
        if (prev.kind !== "ready") return prev;
        return {
          ...prev,
          routines: prev.routines.map((item) => {
            if (item.id !== id) return item;
            if (result.routine) return result.routine;
            if (item.schedule.type !== "webhook") return item;
            return {
              ...item,
              schedule: {
                ...item.schedule,
                captureMode,
              },
            };
          }),
        };
      });
    }
    return result;
  };

  const handleSendWebhookTestEvent = async (
    id: string,
  ): Promise<RoutinesMutationResult<WebhookTestEventResult>> => {
    if (!activeStore.sendWebhookTestEvent) {
      return { ok: false, message: copy.webhook.testEventError, code: "unavailable" };
    }
    const sendTest = activeStore.sendWebhookTestEvent;
    const result = await dedupeWebhookMutation(`test:${id}`, () => sendTest(id));
    if (result.ok && result.routine) {
      const capturedSample = result.routine.capturedSample;
      if (capturedSample) {
        setLoadState((prev) => {
          if (prev.kind !== "ready") return prev;
          return {
            ...prev,
            routines: prev.routines.map((item) => {
              if (item.id !== id || item.schedule.type !== "webhook") return item;
              return {
                ...item,
                schedule: {
                  ...item.schedule,
                  capturedSample,
                },
              };
            }),
          };
        });
      }
      setStatusNotice(copy.webhook.testEventSuccess);
    }
    return result;
  };

  const handleListWebhookDeliveries = async (
    id: string,
    limit = 20,
  ): Promise<WebhookDeliveriesListResult> => {
    if (!activeStore.listWebhookDeliveries) {
      return { ok: false, message: copy.webhook.deliveriesError, code: "unavailable" };
    }
    return activeStore.listWebhookDeliveries(id, limit);
  };

  const handleReplayWebhookDelivery = async (
    id: string,
    deliveryId: string,
  ): Promise<RoutinesMutationResult<WebhookDeliveryRecord>> => {
    if (!activeStore.replayWebhookDelivery) {
      return { ok: false, message: copy.webhook.deliveryReplayError, code: "unavailable" };
    }
    const replay = activeStore.replayWebhookDelivery;
    return dedupeWebhookMutation(`replay:${id}:${deliveryId}`, () => replay(id, deliveryId));
  };

  const routines = loadState.kind === "ready" ? loadState.routines : [];
  const summary = summarizeRoutines(routines);
  const filteredRoutines = filterRoutines(routines, statusFilter, searchQuery);
  const canCreate = loadState.kind === "ready";
  const selectedRoutine =
    selectedRoutineId !== null
      ? filteredRoutines.find((item) => item.id === selectedRoutineId) ?? null
      : null;

  // A refresh or toggle can move a selected routine out of the current results.
  // Do not reopen stale detail on a later filter change.
  if (loadState.kind === "ready" && selectedRoutineId !== null && !selectedRoutine) {
    setSelectedRoutineId(null);
  }

  const selectRoutine = (id: string | null) => {
    setSelectedRoutineId(id);
    if (id !== null && createOpen) {
      closeCreate();
    }
  };

  const setStatusFilter = (next: RoutineStatusFilter) => {
    setSelectedRoutineId(null);
    setStatusFilterState(next);
  };

  const setSearchQuery = (next: string) => {
    setSearchQueryState(next);
  };

  const clearFilters = () => {
    setStatusFilter("all");
    setSearchQueryState("");
  };

  const retry = () => {
    setReloadNonce((n) => n + 1);
  };

  return {
    loadState,
    routines,
    filteredRoutines,
    summary,
    statusFilter,
    searchQuery,
    selectedRoutineId: selectedRoutine ? selectedRoutine.id : null,
    selectedRoutine,
    createOpen,
    selectedTemplate,
    canCreate,
    statusNotice,
    setStatusFilter,
    setSearchQuery,
    selectRoutine,
    openCreate,
    openCreateWithTemplate,
    closeCreate,
    toggleCreate,
    clearFilters,
    retry,
    setStatusNotice,
    handleCreateRoutine,
    handleChangeBot,
    handleToggleEnabled,
    handleRunNow,
    handleDelete,
    handleRotateWebhookSecret,
    handleToggleCaptureMode,
    handleSendWebhookTestEvent,
    handleListWebhookDeliveries,
    handleReplayWebhookDelivery,
  };
}
