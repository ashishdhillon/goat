import { newId } from "../../../host/client.ts";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "../types.ts";

type CreateSchedule = (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;

/** A refusal the host answered definitively: nothing was created, so a corrected request may use a new key. */
export function isDefinitiveScheduleFailure(result: RoutinesMutationResult<RoutineEntry>): boolean {
  return !result.ok && (result.code === "invalid_request" || result.code === "not_found");
}

/**
 * One unconfirmed schedule request per routine (`v1:<id>`, `v2:<id>` or `inline:<id>`), shared by the builder's
 * retry and every card's Activate: each retry sends the same clientRequestId and payload, so the host's receipt
 * answers a create that already applied. The request is dropped only once the host confirmed or definitively refused it.
 */
export interface ScheduleActivations {
  activate(
    routineKey: string,
    build: () => Omit<CreateRoutineInput, "clientRequestId">,
    create: CreateSchedule,
  ): Promise<RoutinesMutationResult<RoutineEntry>>;
  unresolved(routineKey: string): boolean;
}

export function createScheduleActivations(): ScheduleActivations {
  const unconfirmed = new Map<string, CreateRoutineInput>();
  return {
    async activate(routineKey, build, create) {
      const input = unconfirmed.get(routineKey) ?? { ...build(), clientRequestId: newId() };
      unconfirmed.set(routineKey, input);
      const result = await create(input);
      if (result.ok || isDefinitiveScheduleFailure(result)) unconfirmed.delete(routineKey);
      return result;
    },
    unresolved: (routineKey) => unconfirmed.has(routineKey),
  };
}
