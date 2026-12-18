import { useState, useSyncExternalStore } from "react";
import type { TeamRoutineDeleteReceipt, TeamRoutineView } from "@goat2/contracts-rs";
import { useOptionalHostClient } from "../../host/HostProvider.tsx";
import { useHostCapability } from "../../host/hostCapabilityHook.ts";
import { HostErrorText } from "../../i18n/HostErrorText";
import { useWebT, type WebLocale } from "../../i18n/index.ts";
import { INK, MUTED, text } from "../../providers/ui.tsx";
import {
  CARD_STYLE,
  disabledStyle,
  PRIMARY_BUTTON,
  SECONDARY_BUTTON,
  SUBTLE_BOX_STYLE,
} from "../projects/styles.tsx";
import { TeamRoutineBuilder } from "./dag/TeamRoutineBuilder.tsx";
import { TeamRoutineCard, type TeamRoutineDisplay } from "./dag/TeamRoutineCard.tsx";
import { createScheduleActivations, scheduleActivationsFor } from "./dag/scheduleActivations.ts";
import { createTeamRoutinesV2Client, type TeamRoutineV2CommandPort } from "./dag/teamRoutinesV2Client.ts";
import {
  createHostTeamRoutinesCatalog,
  createTeamRoutinesResource,
  parseInlineTeamRoutinePrompt,
  parseTeamRoutineRefPrompt,
  parseTeamRoutineV2RefPrompt,
  type TeamRoutinesCatalogPort,
} from "./teamRoutinesClient.ts";
import type {
  CreateRoutineInput,
  RoutineBotOption,
  RoutineEntry,
  RoutinesMutationResult,
} from "./types.ts";

const ERROR_STYLE = text(12, "var(--signal-danger)");

function resolvableFileSpecId(spec: TeamRoutineView): string | null {
  const file = spec.sourceFile?.trim();
  if (!file) return null;
  const match = spec.formatVersion === 2
    ? /^team-routines-v2\/([A-Za-z0-9_-]{1,64})\.v2\.json$/.exec(file)
    : /^([A-Za-z0-9_-]{1,64})\.(toml|json)$/.exec(file);
  return match && match[1] === spec.id ? spec.id : null;
}

interface UndoState {
  readonly receipt: TeamRoutineDeleteReceipt;
  readonly name: string;
  readonly pending: boolean;
  readonly error: string | null;
}

export interface TeamRoutinesPanelProps {
  readonly catalog?: TeamRoutinesCatalogPort;
  readonly routines: readonly RoutineEntry[];
  readonly bots: readonly RoutineBotOption[];
  readonly locale: WebLocale;
  readonly teamRoutinesV2Enabled?: boolean;
  readonly teamRoutinesV2Client?: TeamRoutineV2CommandPort | null;
  readonly onCreateScheduledRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onToggleEnabled: (id: string, enabled: boolean) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onRunNow: (id: string) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onDeleteScheduledRoutine: (id: string) => Promise<RoutinesMutationResult>;
}

export function TeamRoutinesPanel({
  catalog,
  routines,
  bots,
  locale,
  teamRoutinesV2Enabled,
  teamRoutinesV2Client,
  onCreateScheduledRoutine,
  onToggleEnabled,
  onRunNow,
  onDeleteScheduledRoutine,
}: TeamRoutinesPanelProps) {
  const t = useWebT();
  const hostClient = useOptionalHostClient();
  const observedV2 = useHostCapability(hostClient, "teamRoutinesV2");
  const v2Enabled = teamRoutinesV2Enabled ?? observedV2 === true;
  const v2 = teamRoutinesV2Client !== undefined ? teamRoutinesV2Client : createTeamRoutinesV2Client(hostClient);
  // Per host connection, so an unconfirmed schedule request outlives switching tabs.
  const [ownActivations] = useState(createScheduleActivations);
  const activations = hostClient ? scheduleActivationsFor(hostClient) : ownActivations;
  const [bound, setBound] = useState(() => {
    const resolved = catalog ?? createHostTeamRoutinesCatalog(hostClient);
    return { catalog, hostClient, resource: createTeamRoutinesResource(resolved) };
  });
  if (bound.catalog !== catalog || bound.hostClient !== hostClient) {
    const resolved = catalog ?? createHostTeamRoutinesCatalog(hostClient);
    setBound({ catalog, hostClient, resource: createTeamRoutinesResource(resolved) });
  }
  const catalogState = useSyncExternalStore(bound.resource.subscribe, bound.resource.getSnapshot);
  const [builderOpen, setBuilderOpen] = useState(false);
  const [undo, setUndo] = useState<UndoState | null>(null);

  const displays: readonly TeamRoutineDisplay[] = (() => {
    const referencedByFileId = new Map<string, RoutineEntry[]>();
    const inlineEntries: Array<{ spec: TeamRoutineView; routine: RoutineEntry }> = [];
    for (const routine of routines) {
      const reference = parseTeamRoutineRefPrompt(routine.prompt) ?? parseTeamRoutineV2RefPrompt(routine.prompt);
      if (reference) {
        const list = referencedByFileId.get(reference);
        if (list) list.push(routine);
        else referencedByFileId.set(reference, [routine]);
      }
      const spec = parseInlineTeamRoutinePrompt(routine.prompt);
      if (spec) inlineEntries.push({ spec, routine });
    }
    const fileRoutines = catalogState.status === "ready" ? catalogState.result.routines : [];
    const items: TeamRoutineDisplay[] = [];
    for (const [index, spec] of fileRoutines.entries()) {
      const resolvableId = resolvableFileSpecId(spec);
      const matches = resolvableId ? referencedByFileId.get(resolvableId) ?? [] : [];
      if (matches.length === 0) {
        items.push({
          key: `file:${spec.sourceFile ?? `${spec.id}:${index}`}`,
          spec,
          scheduledRoutine: null,
          inline: false,
          resolvableFile: resolvableId !== null,
        });
      } else {
        for (const scheduledRoutine of matches) {
          items.push({
            key: `file-schedule:${scheduledRoutine.id}`,
            spec,
            scheduledRoutine,
            inline: false,
            resolvableFile: true,
          });
        }
      }
    }
    for (const entry of inlineEntries) {
      items.push({
        key: `inline:${entry.routine.id}`,
        spec: entry.spec,
        scheduledRoutine: entry.routine,
        inline: true,
        resolvableFile: false,
      });
    }
    return items;
  })();

  const deleteDefinition = async (spec: TeamRoutineView, force = false): Promise<RoutinesMutationResult> => {
    if (!v2) return { ok: false, message: t("settings.routines.team.unavailable"), code: "unavailable" };
    const result = await v2.deleteTeamRoutine(spec.id, force);
    if (!result.ok) return { ok: false, message: result.message, code: "error", ...(result.reason ? { reason: result.reason } : {}) };
    setUndo({ receipt: result.value, name: spec.name, pending: false, error: null });
    bound.resource.reload();
    return { ok: true };
  };

  const restoreDefinition = async () => {
    if (!undo || undo.pending) return;
    if (!v2) {
      setUndo({ ...undo, error: t("settings.routines.team.unavailable") });
      return;
    }
    setUndo({ ...undo, pending: true, error: null });
    const result = await v2.restoreTeamRoutine(undo.receipt.receiptId);
    if (result.ok) {
      setUndo(null);
      bound.resource.reload();
    } else {
      setUndo({
        ...undo,
        pending: false,
        error: result.reason === "scheduled_task_busy" || result.reason === "idempotency_conflict"
          ? t("settings.routines.team.restoreConflict")
          : result.message || t("settings.routines.team.restoreFailed"),
      });
    }
  };

  const existingIds = new Set(displays.map((display) => display.spec.id));
  const issues = catalogState.status === "ready" ? catalogState.result.issues : [];

  return (
    <section aria-label={t("settings.routines.team.title")} className="dag-team-routines">
      <div className="dag-routine-header">
        <div className="dag-routine-summary">
          <h2 className="dag-panel-title">{t("settings.routines.team.title")}</h2>
          <p className="dag-panel-subtitle">{t("settings.routines.team.subtitle")}</p>
        </div>
        <button type="button" onClick={() => setBuilderOpen((open) => !open)} style={builderOpen ? SECONDARY_BUTTON : PRIMARY_BUTTON}>
          {builderOpen ? t("settings.routines.team.closeBuilderButton") : t("settings.routines.team.newButton")}
        </button>
      </div>

      {builderOpen ? (
        <TeamRoutineBuilder
          bots={bots}
          existingIds={existingIds}
          v2={v2}
          v2Enabled={v2Enabled}
          activations={activations}
          onCreateScheduledRoutine={onCreateScheduledRoutine}
          onClose={() => setBuilderOpen(false)}
          onSaved={() => bound.resource.reload()}
        />
      ) : null}

      {issues.length > 0 ? (
        <section role="alert" aria-label={t("settings.routines.team.issuesHeading", { count: issues.length })} style={SUBTLE_BOX_STYLE}>
          <div className="dag-issue-heading">
            <span aria-hidden="true" className="dag-warning-dot" />
            <span>{t("settings.routines.team.issuesHeading", { count: issues.length })}</span>
          </div>
          {issues.map((issue) => (
            <div key={`${issue.file}:${issue.error}`} className="dag-issue">
              <span className="dag-step-id">{issue.file}</span>
              <span className="dag-approval-expiry">{issue.error}</span>
            </div>
          ))}
        </section>
      ) : null}

      {catalogState.status === "loading" ? (
        <div role="status" style={{ ...CARD_STYLE, ...text(12, MUTED) }}>{t("settings.routines.team.loading")}</div>
      ) : catalogState.status === "error" && displays.length === 0 ? (
        <div role="alert" style={CARD_STYLE}>
          <div style={text(13, INK, 600)}>{t("settings.routines.team.errorTitle")}</div>
          {catalogState.message ? <div style={text(12, MUTED)}><HostErrorText message={catalogState.message} /></div> : null}
          <button type="button" onClick={() => bound.resource.reload()} style={SECONDARY_BUTTON}>{t("settings.routines.team.retryButton")}</button>
        </div>
      ) : (catalogState.status === "unavailable" || catalogState.status === "disconnected") && displays.length === 0 ? (
        <div role="status" style={{ ...CARD_STYLE, ...text(12, MUTED) }}>{t("settings.routines.team.unavailable")}</div>
      ) : displays.length === 0 ? (
        <div style={CARD_STYLE}>
          <div style={text(13, INK, 600)}>{t("settings.routines.team.emptyTitle")}</div>
          <div style={text(12, MUTED)}>{t("settings.routines.team.emptyBody")}</div>
        </div>
      ) : (
        displays.map((display) => (
          <TeamRoutineCard
            key={display.key}
            display={display}
            bots={bots}
            locale={locale}
            v2={v2}
            v2Enabled={v2Enabled}
            activations={activations}
            onCreateScheduledRoutine={onCreateScheduledRoutine}
            onToggleEnabled={onToggleEnabled}
            onRunNow={onRunNow}
            onDeleteScheduledRoutine={onDeleteScheduledRoutine}
            onDeleteDefinition={deleteDefinition}
          />
        ))
      )}

      {undo ? (
        <div className="dag-undo-toast" role="status" data-team-routine-undo="">
          <span>{t("settings.routines.team.deletedUndo", { name: undo.name })}</span>
          <button type="button" disabled={undo.pending} onClick={() => void restoreDefinition()} style={{ ...SECONDARY_BUTTON, ...disabledStyle(undo.pending) }}>
            {undo.pending ? t("settings.routines.team.restoring") : t("settings.routines.team.undo")}
          </button>
          {undo.error ? <span role="alert" style={ERROR_STYLE}>{undo.error}</span> : null}
        </div>
      ) : null}
    </section>
  );
}
