import type {
  ScheduledTaskSchedule,
  TeamRoutineDefinitionInput,
  TeamRoutineStepInput,
  TeamRoutineStepView,
} from "@goat2/contracts-rs";
import { webT } from "../../../i18n/index.ts";
import { serializeInlineTeamRoutinePrompt } from "../teamRoutinesClient.ts";
import {
  normalizeWeekdays,
  type CreateRoutineInput,
  type RoutineEntry,
  type RoutineSchedule,
  type RoutinesMutationResult,
} from "../types.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";
import { createScheduleActivations, isDefinitiveScheduleFailure, type ScheduleActivations } from "./scheduleActivations.ts";

export function toRoutineSchedule(schedule: ScheduledTaskSchedule): RoutineSchedule {
  if (schedule.type === "interval") return { type: "interval", everyMs: schedule.everyMs };
  if (schedule.type === "fixed_time") {
    const weekdays = normalizeWeekdays(schedule.weekdays);
    return { type: "fixed_time", timeOfDay: schedule.timeOfDay, ...(weekdays ? { weekdays } : {}) };
  }
  return {
    type: "webhook",
    ...(schedule.signature?.secretSet !== undefined ? { signatureSet: schedule.signature.secretSet } : {}),
    ...(schedule.signature?.header !== undefined ? { signatureHeader: schedule.signature.header } : {}),
  };
}

function toWireSchedule(schedule: RoutineSchedule): ScheduledTaskSchedule {
  if (schedule.type === "interval") return { type: "interval", everyMs: schedule.everyMs };
  if (schedule.type === "fixed_time") {
    const weekdays = normalizeWeekdays(schedule.weekdays);
    return { type: "fixed_time", timeOfDay: schedule.timeOfDay, ...(weekdays ? { weekdays } : {}) };
  }
  return {
    type: "webhook",
    ...(schedule.signatureHeader
      ? { signature: { header: schedule.signatureHeader, secretSet: Boolean(schedule.signatureSet) } }
      : {}),
  };
}

export interface SaveTeamRoutineFlowInput {
  readonly id: string;
  readonly name: string;
  readonly schedule: RoutineSchedule;
  readonly maxParallelSteps: number;
  readonly steps: readonly TeamRoutineStepInput[];
  readonly v2?: TeamRoutineV2CommandPort | null;
  /** Shared with the cards, so a card's Activate reuses an unconfirmed request of this builder. */
  readonly activations?: ScheduleActivations;
  readonly onCreateScheduledRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
}

export type SaveTeamRoutineFlowResult = RoutinesMutationResult<RoutineEntry> & {
  /** Retries only an unconfirmed schedule create, with the same request key, so the host replays a create that applied. */
  readonly retryScheduling?: () => Promise<RoutinesMutationResult<RoutineEntry>>;
  /** Whether a separate v2 definition was saved before the schedule create failed. */
  readonly definitionSaved?: boolean;
};

async function createWithRetry(
  routineKey: string,
  input: Omit<CreateRoutineInput, "clientRequestId">,
  { activations = createScheduleActivations(), onCreateScheduledRoutine }: SaveTeamRoutineFlowInput,
  definitionSaved: boolean,
): Promise<SaveTeamRoutineFlowResult> {
  const createSchedule = () => activations.activate(routineKey, () => input, onCreateScheduledRoutine);
  const scheduled = await createSchedule();
  if (scheduled.ok) return scheduled;
  // A definite refusal leaves the draft editable: the corrected save sends a new request.
  if (isDefinitiveScheduleFailure(scheduled)) return { ...scheduled, definitionSaved };
  return { ...scheduled, retryScheduling: createSchedule, definitionSaved };
}

/** Bot-only routines retain the inline v1 scheduler format. Approval routines are durable v2 definitions. */
export async function saveTeamRoutineFlow(flow: SaveTeamRoutineFlowInput): Promise<SaveTeamRoutineFlowResult> {
  const { id, name, schedule, maxParallelSteps, steps, v2 } = flow;
  const hasApproval = steps.some((step) => step.kind === "approval");
  if (!hasApproval) {
    const prompt = serializeInlineTeamRoutinePrompt({
      id,
      name,
      enabled: true,
      schedule,
      maxParallelSteps,
      steps: steps.map((step) => {
        const { kind: _kind, approvalTimeoutMs: _approvalTimeoutMs, ...botStep } = step;
        return botStep as TeamRoutineStepView;
      }),
    });
    return createWithRetry(`inline:${id}`, {
      title: name,
      prompt,
      enabled: true,
      schedule,
      notificationPolicy: "all_runs",
      boundThreadId: null,
    }, flow, false);
  }
  if (!v2) return { ok: false, message: webT("settings.routines.team.unavailable"), code: "unavailable" };
  const definition: TeamRoutineDefinitionInput = {
    id,
    name,
    enabled: true,
    schedule: toWireSchedule(schedule),
    maxParallelSteps,
    steps: steps.map((step) => ({ ...step })),
  };
  const saved = await v2.saveTeamRoutine(definition);
  if (!saved.ok) return { ok: false, message: saved.message, code: "error" };
  if (saved.value.formatVersion !== 2 || saved.value.routineId !== id) {
    return { ok: false, message: webT("settings.routines.team.actionFailed"), code: "error" };
  }
  return createWithRetry(`v2:${id}`, {
    title: name,
    prompt: `team-routine:v2/${id}`,
    teamRoutineV2Ref: id,
    enabled: true,
    schedule,
    notificationPolicy: "all_runs",
    boundThreadId: null,
  }, flow, true);
}
