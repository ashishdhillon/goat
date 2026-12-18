import { describe, expect, it, vi } from "vitest";
import type { TeamRoutineRunSummaryView } from "@goat2/contracts-rs";
import { createTeamRoutineRunsStore } from "./TeamRoutineRunsDrawer.tsx";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

function waitingRun(revision = 4): TeamRoutineRunSummaryView {
  return {
    runId: "run-1",
    routineId: "release",
    routineName: "Release",
    status: "waiting_approval",
    revision,
    startedAtMs: 1_000,
    steps: [
      {
        stepId: "approve",
        kind: "approval",
        status: "waiting_approval",
        approval: {
          approvalRequestId: "wfapr_1",
          question: "Ship this release?",
          requestedAtMs: 1_000,
          expiresAtMs: 86_401_000,
        },
      },
      { stepId: "publish", dependsOn: ["approve"], status: "pending" },
    ],
  };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => { resolve = done; });
  return { promise, resolve };
}

describe("team routine run decisions", () => {
  it("marks only the chosen approval optimistic and rolls a conflict back before reloading", async () => {
    const answer = deferred<Awaited<ReturnType<TeamRoutineV2CommandPort["decideTeamRoutineApproval"]>>>();
    const reload = deferred<Awaited<ReturnType<TeamRoutineV2CommandPort["listTeamRoutineRuns"]>>>();
    const listTeamRoutineRuns = vi.fn()
      .mockResolvedValueOnce({ ok: true as const, value: [waitingRun()] })
      .mockReturnValueOnce(reload.promise);
    const port: TeamRoutineV2CommandPort = {
      saveTeamRoutine: vi.fn(),
      listTeamRoutineRuns,
      decideTeamRoutineApproval: vi.fn(() => answer.promise),
      deleteTeamRoutine: vi.fn(),
      restoreTeamRoutine: vi.fn(),
    };
    const store = createTeamRoutineRunsStore(port, "release");
    await store.refresh();

    const deciding = store.decide("run-1", "approve", "approved");
    const optimistic = store.getSnapshot().runs[0]!;
    expect(optimistic.steps[0]?.approval?.decision).toBe("approved");
    expect(optimistic.steps[0]?.status).toBe("running");
    expect(optimistic.steps[1]?.status).toBe("pending");
    expect(store.getSnapshot().decidingKey).toBe("run-1:approve");
    expect(port.decideTeamRoutineApproval).toHaveBeenCalledWith({
      runId: "run-1",
      stepId: "approve",
      approvalRequestId: "wfapr_1",
      decision: "approved",
      expectedRevision: 4,
    });

    answer.resolve({ ok: false, message: "Stale run", reason: "scheduled_task_busy" });
    await Promise.resolve();
    await Promise.resolve();
    const rolledBack = store.getSnapshot().runs[0]!;
    expect(rolledBack.steps[0]?.approval?.decision).toBeUndefined();
    expect(rolledBack.steps[0]?.status).toBe("waiting_approval");
    expect(store.getSnapshot().message).toBe("decisionConflict");
    expect(listTeamRoutineRuns).toHaveBeenCalledTimes(2);

    reload.resolve({ ok: true, value: [waitingRun(5)] });
    await deciding;
    expect(store.getSnapshot().runs[0]?.revision).toBe(5);
    expect(store.getSnapshot().message).toBe("decisionConflict");
    expect(store.getSnapshot().decidingKey).toBeNull();
    store.dispose();
  });

  it("commits the returned revision and refreshes after an answer", async () => {
    const committed = waitingRun(5);
    committed.status = "running";
    committed.steps[0]!.status = "succeeded";
    const port: TeamRoutineV2CommandPort = {
      saveTeamRoutine: vi.fn(),
      listTeamRoutineRuns: vi.fn(async () => ({ ok: true as const, value: [waitingRun()] })),
      decideTeamRoutineApproval: vi.fn(async () => ({ ok: true as const, value: committed })),
      deleteTeamRoutine: vi.fn(),
      restoreTeamRoutine: vi.fn(),
    };
    const store = createTeamRoutineRunsStore(port, "release");
    await store.refresh();
    await store.decide("run-1", "approve", "approved");
    expect(port.listTeamRoutineRuns).toHaveBeenCalledTimes(2);
    expect(store.getSnapshot().decidingKey).toBeNull();
    store.dispose();
  });
});
