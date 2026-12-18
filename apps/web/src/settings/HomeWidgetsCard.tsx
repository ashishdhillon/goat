// Settings > Devices > Home screen widgets. Technical template/source details stay behind one-line summary rows;
// the live preview subscribes only while this card is mounted.
import { useCallback, useEffect, useState } from "react";
import type { HomeWidgetDataSource, HomeWidgetSnapshot, HomeWidgetSpec, HomeWidgetTemplate } from "@goat2/contracts-rs";
import type { HostClient } from "../host/client.ts";
import { useWebT } from "../i18n/index.ts";
import { CARD_STYLE, CardHeader, INPUT_STYLE, PRIMARY_BUTTON, SECONDARY_BUTTON, SELECT_STYLE, disabledStyle } from "./projects/styles.tsx";
import {
  deleteHomeWidgetSpec, listHomeWidgets, publishRequestId, runHomeWidgetNow, subscribeHomeWidgets, upsertHomeWidgetSpec,
} from "../artifacts/publish/publishApi.ts";
import "../artifacts/artifacts.css";

const INTERVALS = [900, 3600, 21_600, 86_400] as const;


function sourceLabel(source: HomeWidgetDataSource, t: ReturnType<typeof useWebT>): string {
  switch (source.type) {
    case "host_metrics": return t("settings.devices.homeWidgets.source.hostMetrics");
    case "routine_last_output": return t("settings.devices.homeWidgets.source.routineOutput");
    case "local_check_script": return t("settings.devices.homeWidgets.source.localScript");
  }
}

function intervalLabel(seconds: number, t: ReturnType<typeof useWebT>): string {
  if (seconds < 3600) return t("settings.devices.homeWidgets.intervalMinutes", { count: Math.round(seconds / 60) });
  if (seconds < 86_400) return t("settings.devices.homeWidgets.intervalHours", { count: Math.round(seconds / 3600) });
  return t("settings.devices.homeWidgets.intervalHours", { count: 24 });
}

export function HomeWidgetsCard(props: {
  readonly client: HostClient;
  readonly transport?: Parameters<typeof subscribeHomeWidgets>[1];
}) {
  const t = useWebT();
  const [specs, setSpecs] = useState<readonly HomeWidgetSpec[]>([]);
  const [snapshots, setSnapshots] = useState<ReadonlyMap<string, HomeWidgetSnapshot>>(new Map());
  const [loaded, setLoaded] = useState(false);
  const [unavailable, setUnavailable] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(new Set());
  const [adding, setAdding] = useState(false);
  const [busy, setBusy] = useState<string | null>(null);
  const [title, setTitle] = useState(() => t("settings.devices.homeWidgets.defaultTitle"));
  const [template, setTemplate] = useState<HomeWidgetTemplate>("metric_grid");
  const [interval, setInterval] = useState<(typeof INTERVALS)[number]>(900);
  const [enabled, setEnabled] = useState(true);
  const [localScript, setLocalScript] = useState(false);
  const [scriptPath, setScriptPath] = useState("");

  const applySnapshot = useCallback((snapshot: HomeWidgetSnapshot) => {
    setSnapshots((old) => new Map(old).set(snapshot.specId, snapshot));
  }, []);
  const load = useCallback(async () => {
    const answer = await listHomeWidgets(props.client);
    if (answer.ok && !answer.value.available) { setUnavailable(true); setSpecs([]); setSnapshots(new Map()); }
    else if (answer.ok) {
      setSpecs(answer.value.specs); setSnapshots(new Map(answer.value.snapshots.map((s) => [s.specId, s])));
      setUnavailable(false); setError(null);
    } else if (answer.reason === "widgets_unavailable") { setUnavailable(true); setSpecs([]); setSnapshots(new Map()); }
    else setError(answer.message);
    setLoaded(true);
  }, [props.client]);

  // oxlint-disable-next-line goat/react-effect-budget -- The settings card owns one widget list and one live snapshot subscription.
  useEffect(() => {
    void load();
    const stop = subscribeHomeWidgets(props.client, props.transport, {
      onSnapshot: applySnapshot,
      onError: (code) => { if (code === "widgets_unavailable") { setUnavailable(true); setSpecs([]); setSnapshots(new Map()); } },
    });
    return () => { stop?.(); };
  }, [load, props.client, props.transport, applySnapshot]);

  const toggleDetails = (id: string) => setExpanded((old) => {
    const next = new Set(old); if (next.has(id)) next.delete(id); else next.add(id); return next;
  });
  const saveExisting = async (spec: HomeWidgetSpec) => {
    if (busy) return;
    setBusy(spec.id); setError(null);
    const answer = await upsertHomeWidgetSpec(props.client, spec);
    if (answer.ok) setSpecs((old) => old.map((item) => item.id === spec.id ? answer.value : item));
    else setError(answer.message);
    setBusy(null);
  };
  const remove = async (spec: HomeWidgetSpec) => {
    if (spec.builtIn || busy) return;
    setBusy(spec.id);
    const answer = await deleteHomeWidgetSpec(props.client, spec.id);
    if (answer.ok) { setSpecs((old) => old.filter((item) => item.id !== spec.id)); setSnapshots((old) => { const next = new Map(old); next.delete(spec.id); return next; }); }
    else setError(answer.message);
    setBusy(null);
  };
  const run = async (spec: HomeWidgetSpec) => {
    if (busy) return;
    setBusy(spec.id);
    const answer = await runHomeWidgetNow(props.client, spec.id);
    if (answer.ok) applySnapshot(answer.value); else setError(answer.message);
    setBusy(null);
  };
  const add = async () => {
    const cleanTitle = title.trim();
    const cleanPath = scriptPath.trim();
    if (!cleanTitle || (localScript && !cleanPath) || busy) return;
    const id = "custom-" + publishRequestId().slice(-36);
    const spec: HomeWidgetSpec = {
      id, title: cleanTitle, template,
      dataSource: localScript ? { type: "local_check_script", scriptPath: cleanPath } : { type: "host_metrics" },
      deepLinkRoute: "home", hostCollectIntervalSecs: interval, updatedAtMs: Date.now(),
      staleAfterMs: interval * 2000, builtIn: false, enabled,
    };
    setBusy(id); setError(null);
    const answer = await upsertHomeWidgetSpec(props.client, spec);
    if (answer.ok) {
      setSpecs((old) => [...old, answer.value]);
      setAdding(false); setTitle(t("settings.devices.homeWidgets.defaultTitle")); setLocalScript(false); setScriptPath("");
    } else setError(answer.message);
    setBusy(null);
  };

  return <section style={CARD_STYLE} className="home-widgets-card" aria-label={t("settings.devices.homeWidgets.title")} data-home-widgets-card="">
    <CardHeader title={t("settings.devices.homeWidgets.title")} description={t("settings.devices.homeWidgets.description")} action={<button type="button" style={{ ...SECONDARY_BUTTON, ...disabledStyle(busy !== null) }} disabled={busy !== null} onClick={() => setAdding(!adding)}>{t(adding ? "settings.devices.cancel" : "settings.devices.homeWidgets.add")}</button>} />
    {!loaded ? <p className="home-widgets-state" role="status">{t("settings.devices.homeWidgets.loading")}</p> : null}
    {unavailable ? <p className="home-widgets-state" role="status">{t("settings.devices.homeWidgets.unavailable")}</p> : null}
    {error ? <p className="publish-error" role="alert">{error}</p> : null}
    {adding ? <div className="home-widget-editor" data-widget-editor="">
      <label><span>{t("settings.devices.homeWidgets.name")}</span><input style={INPUT_STYLE} value={title} onChange={(e) => setTitle(e.target.value)} /></label>
      <label><span>{t("settings.devices.homeWidgets.template")}</span><select style={SELECT_STYLE} value={template} onChange={(e) => setTemplate(e.target.value as HomeWidgetTemplate)}><option value="metric_grid">{t("settings.devices.homeWidgets.template.metricGrid")}</option><option value="status_list">{t("settings.devices.homeWidgets.template.statusList")}</option><option value="progress_card">{t("settings.devices.homeWidgets.template.progressCard")}</option></select></label>
      <label><span>{t("settings.devices.homeWidgets.interval")}</span><select style={SELECT_STYLE} value={interval} onChange={(e) => setInterval(Number(e.target.value) as (typeof INTERVALS)[number])}>{INTERVALS.map((value) => <option key={value} value={value}>{intervalLabel(value, t)}</option>)}</select></label>
      <label className="home-widget-toggle"><input type="checkbox" checked={enabled} onChange={(e) => setEnabled(e.target.checked)} /><span>{t("settings.devices.homeWidgets.enabled")}</span></label>
      <label className="home-widget-toggle"><input data-widget-local-script="" type="checkbox" checked={localScript} onChange={(e) => setLocalScript(e.target.checked)} /><span>{t("settings.devices.homeWidgets.localScriptToggle")}</span></label>
      <p className="home-widget-help">{t("settings.devices.homeWidgets.localScriptHelp")}</p>
      {localScript ? <label><span>{t("settings.devices.homeWidgets.scriptPath")}</span><input data-widget-script-path="" style={INPUT_STYLE} value={scriptPath} onChange={(e) => setScriptPath(e.target.value)} placeholder={t("settings.devices.homeWidgets.scriptPathPlaceholder")} /></label> : null}
      <div className="home-widget-editor-actions"><button type="button" style={SECONDARY_BUTTON} onClick={() => setAdding(false)}>{t("settings.devices.cancel")}</button><button type="button" style={{ ...PRIMARY_BUTTON, ...disabledStyle(!title.trim() || (localScript && !scriptPath.trim())) }} disabled={!title.trim() || (localScript && !scriptPath.trim()) || busy !== null} onClick={() => void add()}>{t("settings.devices.homeWidgets.save")}</button></div>
    </div> : null}
    {loaded && !unavailable && specs.length === 0 && !adding ? <p className="home-widgets-state">{t("settings.devices.homeWidgets.empty")}</p> : null}
    <div className="home-widget-list">{specs.map((spec) => {
      const snapshot = snapshots.get(spec.id);
      const open = expanded.has(spec.id);
      return <div className="home-widget-item" key={spec.id} data-widget-id={spec.id}>
        <button type="button" className="home-widget-summary" data-widget-summary="" aria-expanded={open} onClick={() => toggleDetails(spec.id)}>
          <span className="home-widget-summary-title">{spec.title}</span><span className="home-widget-summary-meta">{sourceLabel(spec.dataSource, t)} · {intervalLabel(spec.hostCollectIntervalSecs, t)}</span><span aria-hidden="true" className="home-widget-chevron">›</span>
        </button>
        {snapshot ? <div className="home-widget-preview" aria-label={t("settings.devices.homeWidgets.preview")}>{snapshot.items.slice(0, 4).map((item, index) => <span key={`${item.label}:${index}`}><span>{item.label}</span><strong>{item.value}</strong></span>)}</div> : null}
        {open ? <div className="home-widget-details" data-widget-details="">
          <dl><div><dt>{t("settings.devices.homeWidgets.template")}</dt><dd>{t(`settings.devices.homeWidgets.templateName.${spec.template}`)}</dd></div><div><dt>{t("settings.devices.homeWidgets.dataSource")}</dt><dd>{sourceLabel(spec.dataSource, t)}</dd></div><div><dt>{t("settings.devices.homeWidgets.interval")}</dt><dd>{intervalLabel(spec.hostCollectIntervalSecs, t)}</dd></div>{spec.dataSource.type === "local_check_script" ? <div><dt>{t("settings.devices.homeWidgets.scriptPath")}</dt><dd>{spec.dataSource.scriptPath}</dd></div> : null}</dl>
          <label className="home-widget-toggle"><input data-widget-enabled="" type="checkbox" checked={spec.enabled} disabled={busy !== null} onChange={(e) => void saveExisting({ ...spec, enabled: e.target.checked })} /><span>{t("settings.devices.homeWidgets.enabled")}</span></label>
          <div className="home-widget-row-actions"><button type="button" style={SECONDARY_BUTTON} disabled={busy !== null} onClick={() => void run(spec)}>{t("settings.devices.homeWidgets.runNow")}</button>{!spec.builtIn ? <button type="button" style={SECONDARY_BUTTON} disabled={busy !== null} onClick={() => void remove(spec)}>{t("settings.devices.homeWidgets.delete")}</button> : <span className="home-widget-built-in">{t("settings.devices.homeWidgets.builtInDeleteHint")}</span>}</div>
        </div> : null}
      </div>;
    })}</div>
  </section>;
}
