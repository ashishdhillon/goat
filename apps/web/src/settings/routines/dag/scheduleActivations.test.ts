import { describe, expect, it, vi } from "vitest";
import { setWebLocaleForTest } from "../../../i18n/index.ts";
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

  it("settles an earlier request before other content and never sends the earlier content in its place", async () => {
    setWebLocaleForTest("en");
    // The earlier request had applied: nothing new is sent.
    let activations = createScheduleActivations();
    let create = host(LOST, { ok: true });
    await activations.activate("inline:daily", build("old"), create);
    const created = await activations.activate("inline:daily", build("new"), create);
    expect(created).toMatchObject({ ok: false, message: expect.stringContaining("earlier version") });
    expect(create.mock.calls.map(([input]) => input.prompt)).toEqual(["old", "old"]);
    expect(create.mock.calls[1]?.[0].clientRequestId).toBe(create.mock.calls[0]?.[0].clientRequestId);

    // Still unknown: nothing new is sent and the earlier request stays kept.
    activations = createScheduleActivations();
    create = host(LOST, LOST);
    await activations.activate("inline:daily", build("old"), create);
    const unknown = await activations.activate("inline:daily", build("new"), create);
    expect(unknown).toMatchObject({ ok: false, message: expect.stringContaining("not confirmed yet") });
    expect(create.mock.calls.map(([input]) => input.prompt)).toEqual(["old", "old"]);
    expect(activations.unresolved("inline:daily")).toBe(true);

    // Refused definitively: the new content goes out as a new request.
    activations = createScheduleActivations();
    create = host(LOST, REFUSED);
    await activations.activate("inline:daily", build("old"), create);
    expect(await activations.activate("inline:daily", build("new"), create)).toEqual({ ok: true });
    expect(create.mock.calls.map(([input]) => input.prompt)).toEqual(["old", "old", "new"]);
    expect(create.mock.calls[2]?.[0].clientRequestId).not.toBe(create.mock.calls[0]?.[0].clientRequestId);
    setWebLocaleForTest(null);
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
