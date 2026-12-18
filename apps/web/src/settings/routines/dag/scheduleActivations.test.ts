import { describe, expect, it, vi } from "vitest";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "../types.ts";
import { createScheduleActivations } from "./scheduleActivations.ts";

const build = () => ({
  title: "Release",
  prompt: "team-routine:v2/release",
  teamRoutineV2Ref: "release",
  enabled: true,
  schedule: { type: "interval", everyMs: 3_600_000 } as const,
  notificationPolicy: "all_runs" as const,
  boundThreadId: null,
});

describe("createScheduleActivations", () => {
  it("keeps one request per routine until the host confirms or definitively refuses it", async () => {
    const activations = createScheduleActivations();
    const create = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    create
      .mockResolvedValueOnce({ ok: false, message: "Lost answer", code: "unavailable" })
      .mockResolvedValueOnce({ ok: false, message: "Unknown", code: "error" });
    await activations.activate("v2:release", build, create);
    expect(activations.unresolved("v2:release")).toBe(true);
    await activations.activate("v2:release", () => ({ ...build(), title: "Changed" }), create);
    await activations.activate("v2:release", build, create);
    const sent = create.mock.calls.map(([input]) => input);
    expect(sent[1]).toEqual(sent[0]);
    expect(sent[2]).toEqual(sent[0]);
    expect(activations.unresolved("v2:release")).toBe(false);
    await activations.activate("v2:release", build, create);
    expect(create.mock.calls[3]?.[0].clientRequestId).not.toBe(sent[0]?.clientRequestId);
  });

  it("drops a request the host refused definitively", async () => {
    const activations = createScheduleActivations();
    const create = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({
      ok: false,
      message: "Invalid",
      code: "invalid_request",
    }));
    await activations.activate("inline:release", build, create);
    expect(activations.unresolved("inline:release")).toBe(false);
    await activations.activate("inline:release", build, create);
    expect(create.mock.calls[1]?.[0].clientRequestId).not.toBe(create.mock.calls[0]?.[0].clientRequestId);
  });
});
