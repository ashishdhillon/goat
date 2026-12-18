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
  /**
   * Set when an earlier request for this routine, with other content, is still unconfirmed: nothing was sent.
   * Forgetting it (after the person checked the schedules) lets the next save send the new content.
   */
  readonly forgetEarlier?: () => void;
};

interface Entry {
  readonly input: CreateRoutineInput;
  pending: Promise<ActivationResult> | null;
}

/**
 * The schedule requests of a routine (`v1:<id>`, `v2:<id>` or `inline:<id>`) that are in flight, or reached a host
 * whose answer never arrived, shared by the builder and every card. A request is recorded before it is sent. The
 * same content joins the request in flight or resends it (same clientRequestId), so the host's receipt answers it.
 * Other content waits for a request in flight, and is not sent while an earlier one stays unconfirmed: the earlier
 * content is never sent in its place. A request no host received is not kept.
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
    if (owned && slot?.pending) return slot.pending;
    const entry: Entry = owned && slot ? slot : { input, pending: null };
    const keptBefore = owned && slot !== undefined;
    if (owned) kept.set(routineKey, entry);
    const pending = (async (): Promise<ActivationResult> => {
      const result = await create(input);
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
      for (;;) {
        const slot = kept.get(routineKey);
        if (!slot) return send(routineKey, { ...request, clientRequestId: newId() }, create);
        if (payloadOf(slot.input) === payloadOf(request)) return send(routineKey, slot.input, create);
        if (slot.pending) {
          await slot.pending;
          continue;
        }
        return {
          ok: false,
          code: "error",
          message: webT("settings.routines.team.earlierScheduleUnconfirmed"),
          forgetEarlier: () => {
            if (kept.get(routineKey) === slot) kept.delete(routineKey);
          },
        };
      }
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
