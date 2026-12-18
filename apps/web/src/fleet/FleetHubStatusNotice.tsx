import { useState, type CSSProperties } from "react";
import { useOptionalHostClient } from "../host/HostProvider.tsx";
import { fleetUpdateProbe } from "../host/fleetUpdateProbe.ts";
import type { FleetUpdateCheckResult } from "../host/fleetUpdateRpc.ts";
import { Tooltip, TooltipPopup, TooltipTrigger } from "../components/ui/tooltip.tsx";
import { useWebT } from "../i18n/index.ts";
import { useFleetHostNotice } from "../updates/MachineCheckNotices.tsx";
import { fleetMachineName, retryScope } from "../updates/updateEverything.logic.ts";
import type { FleetHubStatus } from "./fleetHubStatus.ts";

const INK = "var(--goat2-ink, var(--fg-primary))";
const MUTED = "var(--goat2-muted, var(--fg-muted))";
const line: CSSProperties = { overflow: "hidden", textOverflow: "ellipsis", whiteSpace: "nowrap", minWidth: 0 };

const text = (color: string, weight = 400): CSSProperties => ({
  boxSizing: "border-box",
  color,
  fontFamily: "var(--font-sans)",
  fontSize: 12,
  fontWeight: weight,
  lineHeight: "18px",
});

function signalOf(reason: FleetHubStatus["reason"]): string {
  return reason === "hub_unreachable" ? "var(--signal-danger)" : "var(--signal-warning)";
}

/** The short Hub condition on this machine's row; the adjacent Fleet notice carries the full next step. */
export function FleetHubStatusLabel({ status, machine }: { readonly status: FleetHubStatus; readonly machine: string }) {
  const tr = useWebT();
  const notice = useFleetHostNotice();
  const label = status.reason === "hub_unreachable"
    ? tr("fleetUpdates.fleet.hubOffline")
    : tr("fleetUpdates.fleet.hubUpdate");
  return (
    <Tooltip>
      <TooltipTrigger
        render={
          <div
            data-fleet-hub-status={status.reason}
            style={{ ...text(signalOf(status.reason), 500), ...line }}
          />
        }
      >
        {label}
      </TooltipTrigger>
      <TooltipPopup>{notice(status, machine)}</TooltipPopup>
    </Tooltip>
  );
}

/** A Child's limited Fleet view, with its remedy visible and the host diagnostic behind Details. */
export function FleetHubStatusNotice({
  check,
  status,
}: {
  readonly check: FleetUpdateCheckResult;
  readonly status: FleetHubStatus;
}) {
  const tr = useWebT();
  const notice = useFleetHostNotice();
  const client = useOptionalHostClient();
  const [checking, setChecking] = useState(false);
  const machine = fleetMachineName(check, status.host);
  const retry = () => {
    if (client === null || checking) return;
    setChecking(true);
    void fleetUpdateProbe(client).request({ force: true, ...retryScope(check, status.host) }).finally(() => setChecking(false));
  };
  return (
    <div
      role="status"
      data-fleet-hub-notice={status.reason}
      style={{ alignItems: "flex-start", display: "flex", gap: 8, minWidth: 0, width: "100%" }}
    >
      <span
        aria-hidden
        style={{ backgroundColor: signalOf(status.reason), borderRadius: 999, flexShrink: 0, height: 7, marginTop: 6, width: 7 }}
      />
      <details style={{ ...text(MUTED), flex: "1 1 0%", minWidth: 0 }}>
        <summary style={{ alignItems: "baseline", cursor: "pointer", display: "flex", flexWrap: "wrap", gap: 8 }}>
          <span style={{ ...text(INK, 500), minWidth: 0 }}>{notice(status, machine)}</span>
          <span style={{ ...text(MUTED, 500), flexShrink: 0, textDecoration: "underline" }}>{tr("settings.machines.details")}</span>
        </summary>
        <div
          data-fleet-hub-diagnostic=""
          style={{ ...text(MUTED), fontFamily: "var(--font-mono)", marginTop: 4, overflowWrap: "break-word", whiteSpace: "pre-wrap" }}
        >
          {status.error}
        </div>
      </details>
      <button
        type="button"
        disabled={client === null || checking}
        onClick={retry}
        className="focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
        style={{
          all: "unset",
          ...text(INK, 500),
          borderRadius: 4,
          cursor: client === null || checking ? "default" : "pointer",
          flexShrink: 0,
          opacity: client === null || checking ? 0.6 : 1,
          textDecoration: "underline",
        }}
      >
        {tr("fleetUpdates.dialog.refresh")}
      </button>
    </div>
  );
}
