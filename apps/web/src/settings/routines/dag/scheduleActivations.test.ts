import { describe, expect, it, vi } from "vitest";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "../types.ts";
import { createScheduleActivations, scheduleActivationsFor } from "./scheduleActivations.ts";

type Result = RoutinesMutationResult<RoutineEntry>;
const LOST: Result = { ok: false, message: "Lost answer", code: "error" };
const OFFLINE: Result = { ok: false, message: "Not connected", code: "unavailable", notSent: true };
const REFUSED: Result = { ok: false, message: "Invalid", code: "invalid_request" };

const build = (prompt = "team-routine:v2/release") => () => ({
  title: "Release",
  prompt,
  teamRoutineV2Ref: "release",
  enabled: true,
  schedule: { type: "interval", everyMs: 3_600_000 } as const,
  notificationPolicy: "all_runs" as const,
  boundThreadId: null,
});

function host(...answers: Result[]) {
  return vi.fn(async (_input: CreateRoutineInput): Promise<Result> => answers.shift() ?? { ok: true });
}

describe("createScheduleActivations", () => {
  it("resends the same content as the same request until the host settles it", async () => {
    const activations = createScheduleActivations();
    const create = host(LOST, LOST);
    await activations.activate("v2:release", build(), create);
    await activations.activate("v2:release", build(), create);
    expect(activations.unresolved("v2:release")).toBe(true);
    expect(await activations.activate("v2:release", build(), create)).toEqual({ ok: true });
    const sent = create.mock.calls.map(([input]) => input);
    expect(sent[1]).toEqual(sent[0]);
    expect(sent[2]).toEqual(sent[0]);
    expect(activations.unresolved("v2:release")).toBe(false);
    await activations.activate("v2:release", build(), create);
    expect(create.mock.calls[3]?.[0].clientRequestId).not.toBe(sent[0]?.clientRequestId);
  });

  it("sends other content as a new request and never the earlier content in its place", async () => {
    const activations = createScheduleActivations();
    const create = host(LOST);
    await activations.activate("inline:daily", build("old"), create);
    expect(await activations.activate("inline:daily", build("new"), create)).toEqual({ ok: true });
    // The host keeps one schedule per routine, so the new request is refused if the earlier one applied.
    expect(create.mock.calls.map(([input]) => input.prompt)).toEqual(["old", "new"]);
    expect(create.mock.calls[1]?.[0].clientRequestId).not.toBe(create.mock.calls[0]?.[0].clientRequestId);
    expect(activations.unresolved("inline:daily")).toBe(false);
  });

  it("records a request before sending it, so a concurrent click resends that same request", async () => {
    const activations = createScheduleActivations();
    const answers: ((result: Result) => void)[] = [];
    const create = vi.fn((_input: CreateRoutineInput) => new Promise<Result>((resolve) => {
      answers.push(resolve);
    }));
    const first = activations.activate("v2:release", build(), create);
    expect(activations.unresolved("v2:release")).toBe(true);
    const second = activations.activate("v2:release", build(), create);
    const other = activations.activate("v2:release", build("team-routine:v2/other"), create);
    await Promise.resolve();
    // Both later clicks wait for the request in flight.
    expect(create).toHaveBeenCalledTimes(1);
    answers[0]?.({ ok: true });
    expect(await first).toEqual({ ok: true });
    await vi.waitFor(() => expect(create).toHaveBeenCalledTimes(3));
    answers.slice(1).forEach((resolve) => resolve({ ok: true }));
    expect(await second).toEqual({ ok: true });
    await other;
    const sent = create.mock.calls.map(([input]) => input);
    // The joined caller resends the settled request through its own create (the host replays it);
    // the other content is a new request.
    const same = sent.filter((input) => input.prompt === "team-routine:v2/release");
    expect(same.map((input) => input.clientRequestId)).toEqual([sent[0]?.clientRequestId, sent[0]?.clientRequestId]);
    const changed = sent.find((input) => input.prompt === "team-routine:v2/other");
    expect(changed?.clientRequestId).not.toBe(sent[0]?.clientRequestId);
  });

  it("keeps a request whose create threw, without leaving it in flight", async () => {
    const activations = createScheduleActivations();
    const create = vi.fn(async (_input: CreateRoutineInput): Promise<Result> => ({ ok: true }));
    create.mockRejectedValueOnce(new Error("socket closed"));
    await expect(activations.activate("v2:release", build(), create)).rejects.toThrow("socket closed");
    expect(activations.unresolved("v2:release")).toBe(true);
    expect(await activations.activate("v2:release", build(), create)).toEqual({ ok: true });
    expect(create.mock.calls[1]?.[0].clientRequestId).toBe(create.mock.calls[0]?.[0].clientRequestId);
  });

  it("keeps no request that never reached a host", async () => {
    const activations = createScheduleActivations();
    const create = host(OFFLINE);
    expect((await activations.activate("inline:daily", build("discarded"), create)).ok).toBe(false);
    expect(activations.unresolved("inline:daily")).toBe(false);
    await activations.activate("inline:daily", build("current"), create);
    expect(create.mock.calls.map(([input]) => input.prompt)).toEqual(["discarded", "current"]);
  });

  it("binds a retry to its exact request even after another activation settled it", async () => {
    const activations = createScheduleActivations();
    const create = host(LOST);
    const first = await activations.activate("v2:release", build(), create);
    expect(await activations.activate("v2:release", build(), create)).toEqual({ ok: true });
    expect(activations.unresolved("v2:release")).toBe(false);
    if (!first.retry) throw new Error("missing retry");
    await first.retry();
    const keys = create.mock.calls.map(([input]) => input.clientRequestId);
    expect(new Set(keys).size).toBe(1);
  });

  it("drops a request the host refused definitively", async () => {
    const activations = createScheduleActivations();
    const create = host(REFUSED, REFUSED);
    await activations.activate("inline:release", build(), create);
    expect(activations.unresolved("inline:release")).toBe(false);
    await activations.activate("inline:release", build(), create);
    expect(create.mock.calls[1]?.[0].clientRequestId).not.toBe(create.mock.calls[0]?.[0].clientRequestId);
  });

  it("keeps one set of activations per host connection", () => {
    const a = {};
    const b = {};
    expect(scheduleActivationsFor(a)).toBe(scheduleActivationsFor(a));
    expect(scheduleActivationsFor(a)).not.toBe(scheduleActivationsFor(b));
  });
});
