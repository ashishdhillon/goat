import { expect, it } from "vitest";
import type { TeamRoutineDefinitionInput } from "@goat2/contracts-rs";
import { createTeamRoutinesV2Client } from "../settings/routines/dag/teamRoutinesV2Client.ts";
import { createHostTeamRoutinesCatalog } from "../settings/routines/teamRoutinesClient.ts";
import { HostClient } from "./client.ts";
import { demoWorld } from "./demoWorld.ts";
import { FakeHost } from "./fakeHost.ts";
import { memoryStorage } from "./outbox.ts";

const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

it("serves team routine v2 definitions, approvals and seven-day restore receipts", async () => {
  const fake = new FakeHost(demoWorld(), { now: () => "2026-12-18T00:00:00.000Z" });
  fake.enableTeamRoutinesV2Scene();
  const host = new HostClient(fake, { outbox: memoryStorage(), cache: null, demo: "test" });
  await tick();
  const client = createTeamRoutinesV2Client(host);

  const catalog = await createHostTeamRoutinesCatalog(host).listTeamRoutines();
  expect(catalog).toMatchObject({
    ok: true,
    routines: [{ id: "release-approval", formatVersion: 2, sourceFile: "team-routines-v2/release-approval.v2.json", steps: expect.arrayContaining([
      expect.objectContaining({ id: "approve", kind: "approval", approvalTimeoutMs: 86_400_000 }),
    ]) }],
  });
  const listed = await client.listTeamRoutineRuns("release-approval");
  expect(listed).toMatchObject({ ok: true, value: [{ runId: "run-release-1", revision: 3, status: "waiting_approval" }] });

  const answered = await client.decideTeamRoutineApproval({
    runId: "run-release-1",
    stepId: "approve",
    approvalRequestId: "wfapr_release_1",
    decision: "approved",
    expectedRevision: 3,
  });
  expect(answered).toMatchObject({ ok: true, value: { revision: 4, status: "running" } });
  expect(await client.decideTeamRoutineApproval({
    runId: "run-release-1",
    stepId: "approve",
    approvalRequestId: "wfapr_release_1",
    decision: "approved",
    expectedRevision: 3,
  })).toMatchObject({ ok: false, reason: "scheduled_task_busy" });

  const definition: TeamRoutineDefinitionInput = {
    id: "second-approval",
    name: "Second approval",
    enabled: true,
    schedule: { type: "interval", everyMs: 60_000 },
    maxParallelSteps: 1,
    steps: [{ id: "approve", kind: "approval", prompt: "Continue?", onFailure: "abort" }],
  };
  expect(await client.saveTeamRoutine(definition)).toEqual({
    ok: true,
    value: { routineId: "second-approval", formatVersion: 2 },
  });
  expect(await createHostTeamRoutinesCatalog(host).listTeamRoutines()).toMatchObject({
    ok: true,
    routines: expect.arrayContaining([
      expect.objectContaining({ id: "second-approval", sourceFile: "team-routines-v2/second-approval.v2.json" }),
    ]),
  });
  const deleted = await client.deleteTeamRoutine("second-approval", true);
  expect(deleted).toMatchObject({
    ok: true,
    value: { routineId: "second-approval", expiresAtMs: Date.parse("2026-12-25T00:00:00.000Z") },
  });
  const receiptId = deleted.ok ? deleted.value.receiptId : "";
  expect(await client.restoreTeamRoutine(receiptId)).toEqual({
    ok: true,
    value: { routineId: "second-approval", formatVersion: 2 },
  });

  host.close();
  fake.close();
});
