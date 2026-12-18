import { newId } from "../../../host/client.ts";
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

interface Entry {
  readonly input: CreateRoutineInput;
  pending: Promise<ActivationResult> | null;
}

/**
 * The schedule requests of a routine (`v1:<id>`, `v2:<id>` or `inline:<id>`) that are in flight, or reached a host
 * whose answer never arrived, shared by the builder and every card. A request is recorded before it is sent. The
 * same content waits for a request in flight and then sends that exact request again (same clientRequestId), through
 * the caller's own create, so the host's receipt answers it and every view learns the outcome. Other content is a
 * new request: the host keeps one schedule per team routine, so it refuses the new one if the earlier one applied.
 * A request no host received is not kept.
 */
export interface ScheduleActivations {
  activate(routineKey: string, build: () => ScheduleRequest, create: CreateSchedule): Promise<ActivationResult>;
  unresolved(routineKey: string): boolean;
}

export function createScheduleActivations(): ScheduleActivations {
  const kept = new Map<string, Entry>();
  const send = (routineKey: string, input: CreateRoutineInput, create: CreateSchedule): Promise<ActivationResult> => {
    const slot = kept.get(routineKey);
    const owned = slot === undefined || slot.input.clientRequestId === input.clientRequestId;
    const entry: Entry = owned && slot ? slot : { input, pending: null };
    const keptBefore = owned && slot !== undefined;
    if (owned) kept.set(routineKey, entry);
    const pending = (async (): Promise<ActivationResult> => {
      let result: RoutinesMutationResult<RoutineEntry>;
      try {
        result = await create(input);
      } catch (error) {
        // Outcome unknown: keep the request (same key next time), but it is no longer in flight.
        if (kept.get(routineKey) === entry) entry.pending = null;
        throw error;
      }
      // Only the still-current record changes itself when answers race.
      const current = kept.get(routineKey) === entry;
      if (current) entry.pending = null;
      const unknown = !result.ok && !isDefinitiveScheduleFailure(result) && !notSent(result);
      // Nothing reached a host: a request kept before stays kept, a new one is not kept.
      const stays = unknown || (notSent(result) && keptBefore);
      if (current && !stays) kept.delete(routineKey);
      return unknown ? { ...result, retry: () => send(routineKey, input, create) } : result;
    })();
    if (owned) entry.pending = pending;
    return pending;
  };
  return {
    async activate(routineKey, build, create) {
      const request = build();
      const slot = kept.get(routineKey);
      if (slot?.pending) await slot.pending.catch(() => undefined);
      // A request that was in flight answers this caller too, even once it settled and was dropped.
      const earlier = kept.get(routineKey) ?? slot;
      if (earlier && payloadOf(earlier.input) === payloadOf(request)) return send(routineKey, earlier.input, create);
      if (earlier && kept.get(routineKey) === earlier && !earlier.pending) kept.delete(routineKey);
      return send(routineKey, { ...request, clientRequestId: newId() }, create);
    },
    unresolved: (routineKey) => kept.has(routineKey),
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
