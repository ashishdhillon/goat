import { newId } from "../../../host/client.ts";
import { webT } from "../../../i18n/index.ts";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "../types.ts";

type CreateSchedule = (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
type ScheduleRequest = Omit<CreateRoutineInput, "clientRequestId">;

/** A refusal the host answered definitively: nothing was created, so a corrected request may use a new key. */
export function isDefinitiveScheduleFailure(result: RoutinesMutationResult<RoutineEntry>): boolean {
  return !result.ok && (result.code === "invalid_request" || result.code === "not_found");
}

function notSent(result: RoutinesMutationResult<RoutineEntry>): boolean {
  return !result.ok && result.notSent === true;
}

/** Same schedule request, key aside: the fields in a fixed order. */
function payloadOf(request: ScheduleRequest | CreateRoutineInput): string {
  const { clientRequestId: _key, ...rest } = request as CreateRoutineInput;
  return JSON.stringify(Object.keys(rest).sort().map((key) => [key, rest[key as keyof typeof rest]]));
}

export type ActivationResult = RoutinesMutationResult<RoutineEntry> & {
  /** Sends this exact request again (same key and payload), so the host's receipt answers it. */
  readonly retry?: () => Promise<RoutinesMutationResult<RoutineEntry>>;
};

/**
 * The schedule requests a host may have applied without the answer arriving, one per routine (`v1:<id>`,
 * `v2:<id>` or `inline:<id>`), shared by the builder and every card. Activating the same content again resends
 * that request (same clientRequestId), so the host's receipt answers it. Activating other content first settles
 * the earlier request through its receipt, and never sends the earlier content in its place. A request that was
 * never sent is not kept.
 */
export interface ScheduleActivations {
  activate(routineKey: string, build: () => ScheduleRequest, create: CreateSchedule): Promise<ActivationResult>;
  unresolved(routineKey: string): boolean;
}

export function createScheduleActivations(): ScheduleActivations {
  const unconfirmed = new Map<string, CreateRoutineInput>();
  const send = async (routineKey: string, input: CreateRoutineInput, create: CreateSchedule): Promise<ActivationResult> => {
    const result = await create(input);
    // Nothing reached a host: a request kept before stays kept, a new one is not kept.
    if (notSent(result)) return result;
    if (!result.ok && !isDefinitiveScheduleFailure(result)) {
      unconfirmed.set(routineKey, input);
      return { ...result, retry: () => send(routineKey, input, create) };
    }
    if (unconfirmed.get(routineKey)?.clientRequestId === input.clientRequestId) unconfirmed.delete(routineKey);
    return result;
  };
  return {
    async activate(routineKey, build, create) {
      const request = build();
      const earlier = unconfirmed.get(routineKey);
      if (earlier && payloadOf(earlier) === payloadOf(request)) return send(routineKey, earlier, create);
      if (earlier) {
        const answer = await send(routineKey, earlier, create);
        if (notSent(answer)) return answer;
        if (answer.ok) {
          return { ok: false, code: "error", message: webT("settings.routines.team.earlierScheduleCreated") };
        }
        if (!isDefinitiveScheduleFailure(answer)) {
          return { ok: false, code: "error", message: webT("settings.routines.team.earlierScheduleUnconfirmed") };
        }
      }
      return send(routineKey, { ...request, clientRequestId: newId() }, create);
    },
    unresolved: (routineKey) => unconfirmed.has(routineKey),
  };
}

const byHost = new WeakMap<object, ScheduleActivations>();

/** The activations of one host connection: they outlive the panel (switching tabs keeps them). */
export function scheduleActivationsFor(host: object): ScheduleActivations {
  const existing = byHost.get(host);
  if (existing) return existing;
  const created = createScheduleActivations();
  byHost.set(host, created);
  return created;
}
