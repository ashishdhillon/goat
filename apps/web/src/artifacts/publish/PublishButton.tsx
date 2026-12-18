// The artifact header's person-only publish action. Configuration is read from the connected host so an unconfigured
// machine explains its disabled control instead of opening a review that cannot succeed.
import { useEffect, useState, useSyncExternalStore } from "react";
import type { HostClient } from "../../host/client.ts";
import { useWebT } from "../../i18n/index.ts";
import { listPublishedApps } from "./publishApi.ts";
import { PublishReviewDialog } from "./PublishReviewDialog.tsx";
import "../artifacts.css";

export function PublishButton(props: {
  readonly client: HostClient;
  readonly artifactId: string;
  readonly version: number;
  readonly className?: string | undefined;
}) {
  const t = useWebT();
  const [configured, setConfigured] = useState<boolean | null>(null);
  const [open, setOpen] = useState(false);
  const [revision, setRevision] = useState(0);
  const connection = useSyncExternalStore(props.client.subscribe, () => props.client.getSnapshot().connection, () => props.client.getSnapshot().connection);
  // oxlint-disable-next-line goat/react-effect-budget -- Publishing availability belongs to this artifact's current host.
  useEffect(() => {
    let cancelled = false;
    void listPublishedApps(props.client, props.artifactId).then((answer) => {
      if (!cancelled) setConfigured(answer.ok ? answer.value.configured : null);
    });
    return () => { cancelled = true; };
  }, [props.client, props.artifactId, revision, connection]);
  const disabled = configured !== true;
  const reason = configured === false ? t("artifacts.publish.notConfigured") : configured === null ? t("artifacts.publish.checking") : t("artifacts.publish.actionDescription");
  return (
    <>
      <button type="button" className={props.className ?? "artifact-action artifact-publish-action"} data-publish-artifact="" disabled={disabled} title={reason} data-tooltip={reason} aria-label={t("artifacts.publish.action")} onClick={() => setOpen(true)}>
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M12 16V4m0 0L7 9m5-5 5 5M5 14v5h14v-5" /></svg>
        <span>{t("artifacts.publish.action")}</span>
      </button>
      {open ? <PublishReviewDialog client={props.client} artifactId={props.artifactId} version={props.version} open onClose={() => setOpen(false)} onChanged={() => setRevision((n) => n + 1)} /> : null}
    </>
  );
}
