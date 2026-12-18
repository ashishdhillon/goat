// The artifact header's person-only publish action. Configuration is read from the connected host so an unconfigured
// machine explains its disabled control instead of opening a review that cannot succeed.
import { useState, useSyncExternalStore } from "react";
import type { HostClient } from "../../host/client.ts";
import { useWebT } from "../../i18n/index.ts";
import { publishAvailabilityStore } from "./publishStores.ts";
import { PublishReviewDialog } from "./PublishReviewDialog.tsx";
import "../artifacts.css";

export function PublishButton(props: {
  readonly client: HostClient;
  readonly artifactId: string;
  readonly version: number;
  readonly className?: string | undefined;
}) {
  const t = useWebT();
  const [open, setOpen] = useState(false);
  const store = publishAvailabilityStore(props.client, props.artifactId);
  const configured = useSyncExternalStore(store.subscribe, store.getSnapshot, store.getSnapshot);
  const disabled = configured !== true;
  const reason = configured === false ? t("artifacts.publish.notConfigured") : configured === null ? t("artifacts.publish.checking") : t("artifacts.publish.actionDescription");
  return (
    <>
      <button type="button" className={props.className ?? "artifact-action artifact-publish-action"} data-publish-artifact="" disabled={disabled} data-tooltip={reason} aria-label={t("artifacts.publish.action")} onClick={() => setOpen(true)}>
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M12 16V4m0 0L7 9m5-5 5 5M5 14v5h14v-5" /></svg>
        <span>{t("artifacts.publish.action")}</span>
      </button>
      {open ? <PublishReviewDialog key={`${props.artifactId}:${props.version}`} client={props.client} artifactId={props.artifactId} version={props.version} open onClose={() => setOpen(false)} onChanged={store.refresh} /> : null}
    </>
  );
}
