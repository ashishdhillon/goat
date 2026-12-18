import type { FleetHostError, FleetHostErrorReason } from "@goat2/contracts-rs";
import type { FleetUpdateCheckResult } from "../host/fleetUpdateRpc.ts";

export type FleetHubErrorReason = Extract<FleetHostErrorReason, "hub_unreachable" | "hub_too_old">;
export type FleetHubStatus = Readonly<FleetHostError & { reason: FleetHubErrorReason }>;

export function isFleetHubErrorReason(reason: string | undefined): reason is FleetHubErrorReason {
  return reason === "hub_unreachable" || reason === "hub_too_old";
}

/** The Hub problem that limits a Child's Fleet view, if the shared update check reported one. */
export function fleetHubStatus(check: FleetUpdateCheckResult | null): FleetHubStatus | null {
  const entry = check?.errors?.find((error) => isFleetHubErrorReason(error.reason));
  return entry !== undefined && isFleetHubErrorReason(entry.reason)
    ? { host: entry.host, error: entry.error, reason: entry.reason }
    : null;
}
