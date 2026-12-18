// @vitest-environment jsdom
// #5704: an open Routines page lists routines again while one shows Running, so Last run settles and Run now turns
// back on without leaving the page. Refreshes run one at a time, stop once nothing runs, and never overwrite a newer
// mutation or reach an unmounted page.
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { RoutineEntry, RoutinesListResult, RoutinesMutationResult, RoutinesStorePort } from "./types.ts";
import { ROUTINE_RUNNING_REFRESH_MS, useRoutinesController, type RoutinesController } from "./useRoutinesController.ts";

(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

function routine(overrides: Partial<RoutineEntry> = {}): RoutineEntry {
  return {
    id: "r1",
    title: "Restart catch-up probe",
    prompt: "Say exactly: restart catchup probe ok",
    enabled: true,
    schedule: { type: "fixed_time", timeOfDay: "10:54" },
    nextRunAt: null,
    lastRunAt: "2026-12-12T18:54:00.000Z",
    lastRunStatus: "running",
    lastRunError: null,
    lastRunThreadId: null,
    notificationPolicy: "all_runs",
    projectTitle: null,
    createdBy: "user",
    createdByThreadId: null,
    createdByThreadTitle: null,
    createdAt: "2026-12-12T18:00:00.000Z",
    boundThreadId: null,
    ...overrides,
  };
}

interface Deferred<T> {
  readonly promise: Promise<T>;
  readonly resolve: (value: T) => void;
}

function deferred<T>(): Deferred<T> {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((r) => (resolve = r));
  return { promise, resolve };
}

/** A store whose every list call waits for the test to answer it. */
function scriptedStore() {
  const lists: Deferred<RoutinesListResult>[] = [];
  const unused = (): Promise<never> => Promise.reject(new Error("not used"));
  const store: RoutinesStorePort & { runs: Deferred<RoutinesMutationResult<RoutineEntry>>[] } = {
    runs: [],
    listRoutines: () => {
      const next = deferred<RoutinesListResult>();
      lists.push(next);
      return next.promise;
    },
    createRoutine: unused,
    updateRoutine: unused,
    setRoutineEnabled: unused,
    runRoutineNow: () => {
      const next = deferred<RoutinesMutationResult<RoutineEntry>>();
      store.runs.push(next);
      return next.promise;
    },
    deleteRoutine: () => Promise.resolve({ ok: true }),
  };
  return { store, lists };
}

let root: Root | null = null;
let container: HTMLDivElement;
let latest: RoutinesController | null = null;

function Probe({ store }: { readonly store: RoutinesStorePort }) {
  latest = useRoutinesController({ store });
  return null;
}

async function settle(): Promise<void> {
  await act(async () => {
    for (let i = 0; i < 5; i += 1) await Promise.resolve();
  });
}

async function mount(store: RoutinesStorePort): Promise<void> {
  root = createRoot(container);
  await act(async () => {
    root?.render(<Probe store={store} />);
  });
}

async function tick(): Promise<void> {
  await act(async () => {
    vi.advanceTimersByTime(ROUTINE_RUNNING_REFRESH_MS);
  });
  await settle();
}

const ok = (routines: readonly RoutineEntry[]): RoutinesListResult => ({ ok: true, routines });

beforeEach(() => {
  vi.useFakeTimers();
  container = document.createElement("div");
  document.body.append(container);
});

afterEach(async () => {
  if (root) {
    const r = root;
    await act(async () => r.unmount());
  }
  root = null;
  latest = null;
  container.remove();
  vi.useRealTimers();
});

describe("useRoutinesController running refresh (#5704)", () => {
  it("moves a routine from Running to its result without a reload, then stops refreshing", async () => {
    const { store, lists } = scriptedStore();
    await mount(store);
    lists[0]?.resolve(ok([routine()]));
    await settle();
    expect(latest?.routines[0]?.lastRunStatus).toBe("running");

    await tick();
    expect(lists).toHaveLength(2);
    // One refresh at a time: a slow answer is not stacked on.
    await tick();
    expect(lists).toHaveLength(2);
    lists[1]?.resolve(ok([routine({ lastRunStatus: "succeeded", runCount: 2 })]));
    await settle();
    expect(latest?.routines[0]?.lastRunStatus).toBe("succeeded");
    expect(latest?.loadState.kind).toBe("ready");

    await tick();
    await tick();
    expect(lists).toHaveLength(2);
  });

  it("drops a refresh that answers after a newer Run now, and refreshes that run until it settles", async () => {
    const { store, lists } = scriptedStore();
    await mount(store);
    lists[0]?.resolve(ok([routine({ lastRunStatus: "succeeded" })]));
    await settle();
    await tick();
    expect(lists).toHaveLength(1);

    let run: Promise<unknown> = Promise.resolve();
    await act(async () => {
      run = latest?.handleRunNow("r1") ?? Promise.resolve();
    });
    store.runs[0]?.resolve({ ok: true, routine: routine({ lastRunStatus: "running" }) });
    await act(async () => {
      await run;
    });
    expect(latest?.routines[0]?.lastRunStatus).toBe("running");

    await tick();
    expect(lists).toHaveLength(2);
    // A second Run now starts while that refresh is out; the refresh then answers with older data.
    await act(async () => {
      run = latest?.handleRunNow("r1") ?? Promise.resolve();
    });
    lists[1]?.resolve(ok([routine({ lastRunStatus: "failed", lastRunError: "old run" })]));
    await settle();
    store.runs[1]?.resolve({ ok: true, routine: routine({ lastRunStatus: "running", runCount: 3 }) });
    await act(async () => {
      await run;
    });
    expect(latest?.routines[0]?.lastRunStatus).toBe("running");
    expect(latest?.routines[0]?.runCount).toBe(3);

    await tick();
    expect(lists).toHaveLength(3);
    lists[2]?.resolve(ok([routine({ lastRunStatus: "succeeded", runCount: 3 })]));
    await settle();
    expect(latest?.routines[0]?.lastRunStatus).toBe("succeeded");
  });

  it("never resurrects a routine deleted while a refresh was out, and stops when the page closes", async () => {
    const { store, lists } = scriptedStore();
    await mount(store);
    lists[0]?.resolve(ok([routine()]));
    await settle();
    await tick();
    expect(lists).toHaveLength(2);
    await act(async () => {
      await latest?.handleDelete("r1");
    });
    expect(latest?.routines).toHaveLength(0);
    lists[1]?.resolve(ok([routine()]));
    await settle();
    expect(latest?.routines).toHaveLength(0);

    const second = scriptedStore();
    await act(async () => root?.unmount());
    root = null;
    await mount(second.store);
    second.lists[0]?.resolve(ok([routine()]));
    await settle();
    await tick();
    expect(second.lists).toHaveLength(2);
    await act(async () => root?.unmount());
    root = null;
    second.lists[1]?.resolve(ok([routine({ lastRunStatus: "succeeded" })]));
    await settle();
    await tick();
    expect(second.lists).toHaveLength(2);
  });

  it("refreshes idle webhook routines while Capture Mode (0-LLM) is enabled so external captured samples arrive", async () => {
    const { store, lists } = scriptedStore();
    await mount(store);
    const waitingHook = routine({
      id: "wh-cap",
      lastRunStatus: "never",
      schedule: {
        type: "webhook",
        signatureSet: true,
        captureMode: true,
        capturedSample: null,
      },
    });
    lists[0]?.resolve(ok([waitingHook]));
    await settle();
    expect(lists).toHaveLength(1);

    await tick();
    expect(lists).toHaveLength(2);
    lists[1]?.resolve(
      ok([
        routine({
          ...waitingHook,
          schedule: {
            type: "webhook",
            signatureSet: true,
            captureMode: false,
            capturedSample: {
              receivedAt: "2026-12-18T10:30:00.000Z",
              verified: true,
              reason: null,
              eventType: "deploy.failed",
              headers: null,
              payload: '{"event_type":"deploy.failed"}',
            },
          },
        }),
      ]),
    );
    await settle();
    const updated = latest?.routines[0];
    expect(updated?.schedule.type === "webhook" && updated.schedule.capturedSample?.eventType).toBe("deploy.failed");

    // Once captureMode turns off and nothing is running, polling stops.
    await tick();
    expect(lists).toHaveLength(2);
  });

  it("preserves rotated one-time credentials across same-rotation Capture Mode polling and clears them when replaced", async () => {
    const { store, lists } = scriptedStore();
    store.rotateWebhookSecret = vi.fn(async () => ({
      ok: true as const,
      routine: {
        secret: "whsec_rotated_once_4455",
        secretPreview: "••••••••4455",
        bearerToken: "tok_rotated_once_4455",
        webhookUrl: "https://hooks.goat.dev/v1/wh_new_1",
        rotatedAt: "2026-12-18T10:35:00.000Z",
      },
    }));
    await mount(store);
    const captureHook = routine({
      id: "wh-rot",
      lastRunStatus: "never",
      schedule: {
        type: "webhook",
        signatureSet: true,
        webhookUrl: "https://hooks.goat.dev/v1/wh_old_0",
        secretPreview: "••••••••0000",
        captureMode: true,
      },
    });
    lists[0]?.resolve(ok([captureHook]));
    await settle();

    await act(async () => {
      await latest?.handleRotateWebhookSecret("wh-rot");
    });
    const afterRotate = latest?.routines[0]?.schedule;
    expect(afterRotate?.type === "webhook" && afterRotate.secret).toBe("whsec_rotated_once_4455");
    expect(afterRotate?.type === "webhook" && afterRotate.bearerToken).toBe("tok_rotated_once_4455");

    // Polling returns masked metadata only for the same rotation -> copyable credentials stay hydrated.
    await tick();
    expect(lists).toHaveLength(2);
    lists[1]?.resolve(
      ok([
        routine({
          ...captureHook,
          schedule: {
            type: "webhook",
            signatureSet: true,
            webhookUrl: "https://hooks.goat.dev/v1/wh_new_1",
            secretPreview: "••••••••4455",
            captureMode: true,
          },
        }),
      ]),
    );
    await settle();
    const afterSamePoll = latest?.routines[0]?.schedule;
    expect(afterSamePoll?.type === "webhook" && afterSamePoll.secret).toBe("whsec_rotated_once_4455");
    expect(afterSamePoll?.type === "webhook" && afterSamePoll.bearerToken).toBe("tok_rotated_once_4455");

    // Server reports a newer rotation preview from another device -> transient credentials are immediately cleared.
    await tick();
    expect(lists).toHaveLength(3);
    lists[2]?.resolve(
      ok([
        routine({
          ...captureHook,
          schedule: {
            type: "webhook",
            signatureSet: true,
            webhookUrl: "https://hooks.goat.dev/v1/wh_new_1",
            secretPreview: "••••••••9999",
            captureMode: false,
          },
        }),
      ]),
    );
    await settle();
    const afterReplacedPoll = latest?.routines[0]?.schedule;
    expect(afterReplacedPoll?.type === "webhook" && afterReplacedPoll.secret).toBeUndefined();
    expect(afterReplacedPoll?.type === "webhook" && afterReplacedPoll.bearerToken).toBeUndefined();
  });
});

