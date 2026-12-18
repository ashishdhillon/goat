import type { CommandResult } from "../wire.ts";
import type { CommandValue, TeamRoutineRunSummaryView, TeamRoutineView } from "@goat2/contracts-rs";
import type { RunFrame } from "./types.ts";

export type FakeRoutineFrame = Extract<RunFrame, {
  type: "list_scheduled_tasks" | "create_scheduled_task" | "update_scheduled_task" | "delete_scheduled_task" |
    "run_scheduled_task" | "list_bot_waits" | "cancel_bot_wait" | "list_team_routines" | "save_team_routine" |
    "list_team_routine_runs" | "decide_team_routine_approval" | "delete_team_routine" | "restore_team_routine";
}>;

/** In-memory fake for the routine commands. Team routine v2 remains opt-in through its scene. */
export class FakeRoutineCommands {
  served = false;
  private definitions = new Map<string, TeamRoutineView>();
  private runs: TeamRoutineRunSummaryView[] = [];
  private trash = new Map<string, TeamRoutineView>();
  private receiptSequence = 0;

  private readonly now: () => number;

  constructor(now: () => number) {
    this.now = now;
  }

  private ok(value: CommandValue): Omit<CommandResult, "reqId"> {
    return { type: "command_result", ok: true, value };
  }

  private unavailable(message: string): Omit<CommandResult, "reqId"> {
    return { type: "command_result", ok: false, error: { code: "unavailable", reason: "unavailable", message, retryable: false } };
  }

  private missing(message: string): Omit<CommandResult, "reqId"> {
    return { type: "command_result", ok: false, error: { code: "not_found", reason: "request_not_found", message, retryable: false } };
  }

  private conflict(message: string): Omit<CommandResult, "reqId"> {
    return { type: "command_result", ok: false, error: { code: "conflict", reason: "scheduled_task_busy", message, retryable: false } };
  }

  enable(): void {
    this.served = true;
    const nowMs = this.now();
    const definition: TeamRoutineView = {
      id: "release-approval",
      name: "Release approval",
      enabled: true,
      formatVersion: 2,
      sourceFile: "team-routines-v2/release-approval.v2.json",
      schedule: { type: "fixed_time", timeOfDay: "16:00", weekdays: [1, 2, 3, 4, 5] },
      maxParallelSteps: 2,
      steps: [
        { id: "verify", botId: "qa", prompt: "Verify the release candidate and its checks.", onFailure: "abort", timeoutMs: 120_000 },
        { id: "approve", kind: "approval", prompt: "Ship this release?", dependsOn: ["verify"], onFailure: "abort", approvalTimeoutMs: 86_400_000 },
        { id: "publish", prompt: "Publish the approved release.", dependsOn: ["approve"], onFailure: "abort", timeoutMs: 120_000 },
      ],
    };
    this.definitions.set(definition.id, definition);
    this.runs = [{
      runId: "run-release-1",
      routineId: definition.id,
      routineName: definition.name,
      status: "waiting_approval",
      revision: 3,
      startedAtMs: nowMs - 120_000,
      steps: [
        { stepId: "verify", botId: "qa", status: "succeeded" },
        {
          stepId: "approve",
          kind: "approval",
          dependsOn: ["verify"],
          status: "waiting_approval",
          approval: {
            approvalRequestId: "wfapr_release_1",
            question: "Ship this release?",
            requestedAtMs: nowMs - 60_000,
            expiresAtMs: nowMs + 86_400_000,
          },
        },
        { stepId: "publish", dependsOn: ["approve"], status: "pending" },
      ],
    }];
  }

  handle(frame: FakeRoutineFrame): Omit<CommandResult, "reqId"> {
    switch (frame.type) {
      case "list_scheduled_tasks":
      case "create_scheduled_task":
      case "update_scheduled_task":
      case "delete_scheduled_task":
      case "run_scheduled_task":
        return this.unavailable("Scheduled tasks are not available on the demo host.");
      case "list_bot_waits":
      case "cancel_bot_wait":
        return this.unavailable("Bot waits are not available on the demo host.");
      case "list_team_routines":
        return this.served
          ? this.ok({ teamRoutines: { routines: [...this.definitions.values()], issues: [] } })
          : this.unavailable("Team routines are not available on the demo host.");
      case "save_team_routine": {
        if (!this.served) return this.unavailable("Team routine v2 is not available on the demo host.");
        const definition = frame.definition;
        if (this.definitions.has(definition.id) && frame.replace !== true) {
          return { type: "command_result", ok: false, error: { code: "invalid_request", reason: "already_exists", message: `Team routine ${definition.id} already exists.`, retryable: false } };
        }
        const formatVersion = definition.steps.some((step) => step.kind === "approval") ? 2 : 1;
        this.definitions.set(definition.id, {
          ...definition,
          steps: definition.steps.map((step) => ({ ...step, ...(step.dependsOn ? { dependsOn: [...step.dependsOn] } : {}) })),
          sourceFile: formatVersion === 2 ? `team-routines-v2/${definition.id}.v2.json` : `${definition.id}.json`,
          ...(formatVersion === 2 ? { formatVersion } : {}),
        });
        return this.ok({ teamRoutineSaved: { routineId: definition.id, formatVersion } });
      }
      case "list_team_routine_runs": {
        if (!this.served) return this.unavailable("Team routine runs are not available on the demo host.");
        const runs = this.runs
          .filter((run) => frame.routineId === undefined || run.routineId === frame.routineId)
          .sort((a, b) => b.startedAtMs - a.startedAtMs)
          .map((run) => ({ ...run, steps: run.steps.map((step) => ({ ...step, ...(step.approval ? { approval: { ...step.approval } } : {}) })) }));
        return this.ok({ teamRoutineRuns: { runs } });
      }
      case "decide_team_routine_approval": {
        if (!this.served) return this.unavailable("Team routine approvals are not available on the demo host.");
        const run = this.runs.find((candidate) => candidate.runId === frame.runId);
        const step = run?.steps.find((candidate) => candidate.stepId === frame.stepId);
        const approval = step?.approval;
        if (!run || !step || !approval || step.status !== "waiting_approval" ||
          approval.approvalRequestId !== frame.approvalRequestId || run.revision !== frame.expectedRevision) {
          return this.conflict("This approval is stale or already settled.");
        }
        const next = {
          ...run,
          status: frame.decision === "approved" ? "running" as const : "failed" as const,
          revision: run.revision + 1,
          steps: run.steps.map((candidate) => {
            if (candidate.stepId === frame.stepId) {
              return {
                ...candidate,
                status: frame.decision === "approved" ? "succeeded" as const : "approval_rejected" as const,
                approval: { ...approval, decision: frame.decision, decidedAtMs: this.now() },
              };
            }
            if (frame.decision === "rejected" && (candidate.dependsOn ?? []).includes(frame.stepId)) {
              return { ...candidate, status: "dependency_skipped" as const, reason: "Approval rejected" };
            }
            return { ...candidate, ...(candidate.approval ? { approval: { ...candidate.approval } } : {}) };
          }),
        };
        this.runs = this.runs.map((candidate) => candidate.runId === run.runId ? next : candidate);
        return this.ok({ teamRoutineRun: next });
      }
      case "delete_team_routine": {
        if (!this.served) return this.unavailable("Team routine deletion is not available on the demo host.");
        const definition = this.definitions.get(frame.routineId);
        if (!definition) return this.missing(`Team routine ${frame.routineId} does not exist.`);
        this.definitions.delete(frame.routineId);
        const receiptId = `receipt-${++this.receiptSequence}`;
        this.trash.set(receiptId, definition);
        let cancelledRuns = 0;
        this.runs = this.runs.map((run) => {
          if (run.routineId !== frame.routineId || run.status !== "waiting_approval") return run;
          cancelledRuns += 1;
          return {
            ...run,
            status: "cancelled",
            revision: run.revision + 1,
            steps: run.steps.map((step) => step.status === "waiting_approval" ? { ...step, status: "approval_expired" as const } : step),
          };
        });
        return this.ok({ teamRoutineDeleted: { receiptId, routineId: frame.routineId, expiresAtMs: this.now() + 604_800_000, cancelledRuns } });
      }
      case "restore_team_routine": {
        if (!this.served) return this.unavailable("Team routine restore is not available on the demo host.");
        const definition = this.trash.get(frame.receiptId);
        if (!definition) return this.missing("This delete receipt does not exist.");
        if (this.definitions.has(definition.id)) return this.conflict("This routine id exists again.");
        this.definitions.set(definition.id, definition);
        this.trash.delete(frame.receiptId);
        return this.ok({ teamRoutineRestored: { routineId: definition.id, formatVersion: definition.formatVersion ?? 1 } });
      }
    }
  }
}
