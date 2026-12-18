// Library > Apps: immutable published snapshots on this machine, refreshed by the host's published_apps_changed hint.
import { useCallback, useEffect, useState } from "react";
import { formatBytes } from "../../lib/formatBytes.ts";
import type { ArtifactPublishVisibility, PublishedAppSummary, PublishedAppsResult } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import { useWebLocale, useWebT } from "../../i18n/index.ts";
import { readLocalApi } from "../../localApi.ts";
import { Button } from "../../components/ui/button.tsx";
import { Input } from "../../components/ui/input.tsx";
import {
  listPublishedApps, openPublishedApp, unpublishArtifactSnapshot, updatePublishedAppVisibility, watchPublishedApps,
  type PublishAnswer,
} from "./publishApi.ts";

function external(url: string): void {
  const api = readLocalApi();
  if (api) void api.shell.openExternal(url);
  else window.open(url, "_blank", "noopener,noreferrer");
}

function VisibilityControl(props: {
  readonly app: PublishedAppSummary;
  readonly disabled: boolean;
  readonly onChange: (visibility: ArtifactPublishVisibility, passcode?: string) => void;
}) {
  const t = useWebT();
  const [draft, setDraft] = useState<ArtifactPublishVisibility>(props.app.visibility);
  const [passcode, setPasscode] = useState("");
  const [passcodeOpen, setPasscodeOpen] = useState(props.app.visibility === "passcode_protected");
  const valid = passcode.length >= 8 && passcode.length <= 128;
  return <div className="published-app-visibility"><select aria-label={t("artifacts.publish.apps.changeVisibility")} data-app-visibility="" value={draft} disabled={props.disabled} onChange={(e) => {
    const next = e.target.value as ArtifactPublishVisibility;
    setDraft(next);
    if (next !== "passcode_protected") { setPasscodeOpen(false); props.onChange(next); }
    else setPasscodeOpen(true);
  }}>
    <option value="private_owner_only">{t("artifacts.publish.visibility.private")}</option>
    <option value="anyone_with_link">{t("artifacts.publish.visibility.link")}</option>
    <option value="passcode_protected">{t("artifacts.publish.visibility.passcode")}</option>
  </select>
  {passcodeOpen ? <span data-app-passcode-field="" className="published-app-passcode"><Input nativeInput data-app-passcode="" type="password" value={passcode} placeholder={t("artifacts.publish.passcodeLabel")} onChange={(e) => setPasscode(e.target.value)} /><Button type="button" variant="outline" disabled={!valid || props.disabled} onClick={() => { props.onChange("passcode_protected", passcode); setPasscode(""); }}>{t("artifacts.publish.apply")}</Button></span> : null}
  </div>;
}

export function PublishedAppsTab(props: {
  readonly client: HostClient;
  readonly transport?: Parameters<typeof watchPublishedApps>[1];
  readonly artifactId?: string | undefined;
}) {
  const t = useWebT();
  const locale = useWebLocale();
  const [result, setResult] = useState<PublishedAppsResult | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [copied, setCopied] = useState<string | null>(null);
  const load = useCallback(async () => {
    const answer = await listPublishedApps(props.client, props.artifactId);
    if (answer.ok) { setResult(answer.value); setError(null); } else setError(answer.message);
  }, [props.client, props.artifactId]);
  // oxlint-disable-next-line goat/react-effect-budget -- The Apps list follows its host while this tab is mounted.
  useEffect(() => {
    void load();
    return watchPublishedApps(props.client, props.transport, () => { void load(); });
  }, [load, props.client, props.transport]);

  const apply = (app: PublishedAppSummary, answer: PublishAnswer<PublishedAppSummary>) => {
    if (answer.ok) setResult((old) => old ? { ...old, apps: old.apps.map((item) => item.snapshotId === app.snapshotId ? answer.value : item) } : old);
    else setError(answer.message);
  };
  const changeVisibility = async (app: PublishedAppSummary, visibility: ArtifactPublishVisibility, passcode?: string) => {
    if (busy) return;
    setBusy(app.snapshotId); setError(null);
    apply(app, await updatePublishedAppVisibility(props.client, { snapshotId: app.snapshotId, visibility, ...(passcode !== undefined ? { passcode } : {}) }));
    setBusy(null);
  };
  const revoke = async (app: PublishedAppSummary) => {
    if (busy) return;
    setBusy(app.snapshotId); setError(null);
    apply(app, await unpublishArtifactSnapshot(props.client, app.snapshotId));
    setBusy(null);
  };
  const open = async (app: PublishedAppSummary) => {
    if (app.url) { external(app.url); return; }
    setBusy(app.snapshotId);
    const answer = await openPublishedApp(props.client, app.snapshotId);
    setBusy(null);
    if (answer.ok) external(answer.value.url); else setError(answer.message);
  };
  const copy = async (app: PublishedAppSummary) => {
    if (!app.url) return;
    try { await navigator.clipboard.writeText(app.url); setCopied(app.snapshotId); } catch { setError(t("artifacts.publish.copyFailed")); }
  };

  if (result === null && error === null) return <div className="published-apps-state" role="status">{t("artifacts.publish.apps.loading")}</div>;
  if (result !== null && !result.configured) return <div className="published-apps-state"><strong>{t("artifacts.publish.notConfigured")}</strong><p>{t("artifacts.publish.notConfiguredDescription")}</p></div>;
  const apps = result?.apps ?? [];
  return <section className="published-apps" aria-label={t("artifacts.publish.apps.title")} data-published-apps="">
    <div className="published-apps-heading"><div><h2>{t("artifacts.publish.apps.title")}</h2><p>{t("artifacts.publish.apps.description")}</p></div>{result ? <span>{t("artifacts.publish.apps.quota", { count: result.quota.apps, max: result.quota.appsMax })}</span> : null}</div>
    {error ? <p role="alert" className="publish-error">{error}</p> : null}
    {apps.length === 0 ? <div className="published-apps-state"><strong>{t("artifacts.publish.apps.emptyTitle")}</strong><p>{t("artifacts.publish.apps.emptyDescription")}</p></div> : <div className="published-apps-list">{apps.map((app) => <article key={app.snapshotId} data-published-app={app.snapshotId} className="published-app-row">
      <div className="published-app-copy"><strong>{app.title}</strong><span>{t(`artifacts.publish.state.${app.state}`)} · {t(`artifacts.publish.visibilityShort.${app.visibility}`)} · {formatBytes(app.publishedBytes)}</span><small>{t("artifacts.publish.apps.expires", { date: new Intl.DateTimeFormat(locale, { dateStyle: "medium" }).format(app.expiresAtMs) })}</small></div>
      {app.state === "active" ? <div className="published-app-actions">
        {app.url ? <Button type="button" size="xs" variant="ghost" onClick={() => void copy(app)}>{t(copied === app.snapshotId ? "artifacts.actions.copied" : "artifacts.publish.copyLink")}</Button> : null}
        <Button type="button" size="xs" variant="ghost" disabled={busy === app.snapshotId} onClick={() => void open(app)}>{t("artifacts.publish.open")}</Button>
        <VisibilityControl key={app.snapshotId + ":" + app.visibility} app={app} disabled={busy !== null} onChange={(visibility, passcode) => void changeVisibility(app, visibility, passcode)} />
        <Button type="button" size="xs" variant="ghost-destructive" disabled={busy !== null} onClick={() => void revoke(app)}>{t("artifacts.publish.revoke")}</Button>
      </div> : null}
    </article>)}</div>}
  </section>;
}
