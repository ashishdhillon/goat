import { describe, expect, it, vi } from "vitest";
import type { TeamRoutineStepInput } from "@goat2/contracts-rs";
import { saveTeamRoutineFlow } from "./teamRoutineSave.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "../types.ts";

const steps: readonly TeamRoutineStepInput[] = [
  { id: "prepare", prompt: "Prepare the release", onFailure: "abort" },
];

function input(overrides: Partial<Parameters<typeof saveTeamRoutineFlow>[0]> = {}) {
  const onCreateScheduledRoutine = vi.fn(async (_input: CreateRoutineInput) => ({ ok: true as const }));
  return {
    id: "release-review",
    name: "Release Review",
    schedule: { type: "interval", everyMs: 3_600_000 } as const,
    maxParallelSteps: 2,
    steps,
    onCreateScheduledRoutine,
    ...overrides,
  };
}

describe("saveTeamRoutineFlow", () => {
  it("keeps the inline v1 flow for bot-only routines", async () => {
    const v2: TeamRoutineV2CommandPort = {
      saveTeamRoutine: vi.fn(),
      listTeamRoutineRuns: vi.fn(),
      decideTeamRoutineApproval: vi.fn(),
      deleteTeamRoutine: vi.fn(),
      restoreTeamRoutine: vi.fn(),
    };
    const args = input({ v2 });
    const result = await saveTeamRoutineFlow(args);
    expect(result.ok).toBe(true);
    expect(v2.saveTeamRoutine).not.toHaveBeenCalled();
    const created = vi.mocked(args.onCreateScheduledRoutine).mock.calls[0]?.[0];
    expect(created?.prompt.startsWith("goat-team-routine/v1\n")).toBe(true);
    expect(created?.teamRoutineV2Ref).toBeUndefined();
  });

  it("saves v2 before creating its referenced schedule", async () => {
    const calls: string[] = [];
    const v2: TeamRoutineV2CommandPort = {
      saveTeamRoutine: vi.fn(async () => {
        calls.push("save");
        return { ok: true as const, value: { routineId: "release-review", formatVersion: 2 } };
      }),
      listTeamRoutineRuns: vi.fn(),
      decideTeamRoutineApproval: vi.fn(),
      deleteTeamRoutine: vi.fn(),
      restoreTeamRoutine: vi.fn(),
    };
    const onCreateScheduledRoutine = vi.fn(async (_input: CreateRoutineInput) => {
      calls.push("schedule");
      return { ok: true as const };
    });
    const result = await saveTeamRoutineFlow(input({
      v2,
      onCreateScheduledRoutine,
      steps: [
        steps[0]!,
        {
          id: "approve",
          kind: "approval",
          prompt: "Ship this release?",
          dependsOn: ["prepare"],
          onFailure: "abort",
          approvalTimeoutMs: 86_400_000,
        },
      ],
    }));
    expect(result.ok).toBe(true);
    expect(calls).toEqual(["save", "schedule"]);
    expect(v2.saveTeamRoutine).toHaveBeenCalledWith(expect.objectContaining({
      id: "release-review",
      steps: expect.arrayContaining([expect.objectContaining({ id: "approve", kind: "approval" })]),
    }));
    expect(onCreateScheduledRoutine).toHaveBeenCalledWith(expect.objectContaining({
      prompt: "team-routine:v2/release-review",
      teamRoutineV2Ref: "release-review",
    }));
  });

  it("does not create a schedule when the v2 definition save fails", async () => {
    const args = input({
      steps: [{ id: "approve", kind: "approval", prompt: "Continue?", onFailure: "abort" }],
      v2: {
        saveTeamRoutine: vi.fn(async () => ({ ok: false as const, message: "Definition refused", reason: "scheduled_task_busy" })),
        listTeamRoutineRuns: vi.fn(),
        decideTeamRoutineApproval: vi.fn(),
        deleteTeamRoutine: vi.fn(),
        restoreTeamRoutine: vi.fn(),
      },
    });
    const result = await saveTeamRoutineFlow(args);
    expect(result).toMatchObject({ ok: false, message: "Definition refused" });
    expect(vi.mocked(args.onCreateScheduledRoutine)).not.toHaveBeenCalled();
  });

  it("offers a scheduling-only retry after the definition is saved", async () => {
    const saveTeamRoutine = vi.fn(async () => ({
      ok: true as const,
      value: { routineId: "release-review", formatVersion: 2 },
    }));
    const onCreateScheduledRoutine = vi.fn(
      async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }),
    );
    onCreateScheduledRoutine.mockResolvedValueOnce({ ok: false, message: "Schedule refused", code: "error" });
    const args = input({
      steps: [{ id: "approve", kind: "approval", prompt: "Continue?", onFailure: "abort" }],
      v2: {
        saveTeamRoutine,
        listTeamRoutineRuns: vi.fn(),
        decideTeamRoutineApproval: vi.fn(),
        deleteTeamRoutine: vi.fn(),
        restoreTeamRoutine: vi.fn(),
      },
      onCreateScheduledRoutine,
    });

    const result = await saveTeamRoutineFlow(args);
    expect(result).toMatchObject({
      ok: false,
      message: "Schedule refused",
      retryScheduling: expect.any(Function),
      definitionSaved: true,
    });
    if (result.ok || !result.retryScheduling) throw new Error("Missing scheduling retry");
    expect(await result.retryScheduling()).toEqual({ ok: true });
    expect(saveTeamRoutine).toHaveBeenCalledTimes(1);
    expect(onCreateScheduledRoutine).toHaveBeenCalledTimes(2);
    expect(onCreateScheduledRoutine.mock.calls[1]?.[0]).toEqual(onCreateScheduledRoutine.mock.calls[0]?.[0]);
    expect(onCreateScheduledRoutine.mock.calls[0]?.[0].clientRequestId).toEqual(expect.any(String));
    expect(onCreateScheduledRoutine.mock.calls[1]?.[0].clientRequestId).toBe(
      onCreateScheduledRoutine.mock.calls[0]?.[0].clientRequestId,
    );
  });

  it("retries a bot-only routine's schedule with the same request key", async () => {
    const onCreateScheduledRoutine = vi.fn(
      async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }),
    );
    onCreateScheduledRoutine.mockResolvedValueOnce({ ok: false, message: "Lost answer", code: "unavailable" });
    const result = await saveTeamRoutineFlow(input({ onCreateScheduledRoutine }));
    expect(result).toMatchObject({ ok: false, retryScheduling: expect.any(Function), definitionSaved: false });
    if (result.ok || !result.retryScheduling) throw new Error("Missing scheduling retry");
    expect(await result.retryScheduling()).toEqual({ ok: true });
    const [first, second] = onCreateScheduledRoutine.mock.calls.map(([call]) => call);
    expect(second).toEqual(first);
    expect(second?.clientRequestId).toBe(first?.clientRequestId);
  });
});
