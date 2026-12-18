// Owner review for one immutable artifact version. Scan findings stay field/line references, passcodes are write-only,
// and a publish retry keeps the request identity of its first attempt.
import { useRef, useState, useSyncExternalStore } from "react";
import { formatBytes } from "../../lib/formatBytes.ts";
import type { ArtifactPublishVisibility, PublishedAppSummary } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import { useWebT, type WebTranslationKey } from "../../i18n/index.ts";
import { openExternalUrl } from "../../surfaces.shell.ts";
import { Button } from "../../components/ui/button.tsx";
import { Input } from "../../components/ui/input.tsx";
import {
  Dialog, DialogDescription, DialogFooter, DialogHeader, DialogPanel, DialogPopup, DialogTitle,
} from "../../components/ui/dialog.tsx";
import {
  openPublishedApp, publishArtifactSnapshot, publishRequestId, unpublishArtifactSnapshot,
  type PublishAnswer,
} from "./publishApi.ts";
import { INACTIVE_PUBLISH_SCAN, publishScanStore } from "./publishStores.ts";

const EXPIRY_DAYS = [1, 7, 30, 90] as const;

function errorKey(answer: Extract<PublishAnswer<unknown>, { ok: false }>): WebTranslationKey {
  switch (answer.reason) {
    case "challenge_expired": return "artifacts.publish.error.challengeExpired";
    case "quota_exceeded": return "artifacts.publish.error.quotaExceeded";
    case "person_only": return "artifacts.publish.error.personOnly";
    case "publish_unavailable": return "artifacts.publish.error.unavailable";
    case "publish_not_configured": return "artifacts.publish.notConfigured";
    case "copy_failed": return "artifacts.publish.copyFailed";
    default: return "artifacts.publish.error.failed";
  }
}

function openExternal(url: string): void {
  void openExternalUrl(url).catch(console.error);
}

const noopSubscribe = () => () => undefined;
const inactiveScan = () => INACTIVE_PUBLISH_SCAN;

export interface PublishReviewDialogProps {
  readonly client: HostClient;
  readonly artifactId: string;
  readonly version: number;
  readonly open: boolean;
  readonly onClose: () => void;
  readonly onChanged?: (() => void) | undefined;
}

export function PublishReviewDialog(props: PublishReviewDialogProps) {
  const t = useWebT();
  const [visibility, setVisibility] = useState<ArtifactPublishVisibility>("anyone_with_link");
  const [days, setDays] = useState<(typeof EXPIRY_DAYS)[number]>(7);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<Extract<PublishAnswer<unknown>, { ok: false }> | null>(null);
  const [approveLocalPaths, setApproveLocalPaths] = useState(false);
  const [redactedConfirm, setRedactedConfirm] = useState(false);
  const [passcode, setPasscode] = useState("");
  const [published, setPublished] = useState<PublishedAppSummary | null>(null);
  const [copied, setCopied] = useState(false);
  const requestId = useRef<string | null>(null);
  const scanStore = publishScanStore(props.client, props.artifactId, props.version, visibility, days);
  const scanning = props.open && published === null;
  const scan = useSyncExternalStore(
    scanning ? scanStore.subscribe : noopSubscribe,
    scanning ? scanStore.getSnapshot : inactiveScan,
    inactiveScan,
  );
  const challenge = scanning ? scan.challenge : null;
  const loading = scanning && scan.loading;
  const displayError = error ?? (scanning ? scan.error : null);

  const resetReview = () => {
    setError(null);
    setApproveLocalPaths(false);
    setRedactedConfirm(false);
    requestId.current = null;
  };

  const passcodeValid = visibility !== "passcode_protected" || (passcode.length >= 8 && passcode.length <= 128);
  const needsPathApproval = challenge?.findings.some((finding) => finding.kind === "local_path") ?? false;
  const canPublish = challenge !== null && !loading && !busy && passcodeValid && !challenge.secretFindingsPresent && (!needsPathApproval || approveLocalPaths);

  const submit = async (redacted: boolean) => {
    if (!challenge || busy || !passcodeValid || (needsPathApproval && !approveLocalPaths)) return;
    if (challenge.secretFindingsPresent && !redacted) return;
    setBusy(true); setError(null);
    const submittedPasscode = visibility === "passcode_protected" ? passcode : undefined;
    setPasscode("");
    if (requestId.current === null) requestId.current = publishRequestId();
    const answer = await publishArtifactSnapshot(props.client, {
      approvalId: challenge.approvalId,
      challengeSha256: challenge.challengeSha256,
      approveLocalPaths,
      publishRedactedCopy: redacted,
      ...(submittedPasscode !== undefined ? { passcode: submittedPasscode } : {}),
    }, requestId.current);
    setBusy(false);
    if (answer.ok) {
      setPublished(answer.value); setRedactedConfirm(false); props.onChanged?.();
      return;
    }
    setError(answer);
    if (answer.reason === "challenge_expired") {
      // A fresh scan needs fresh approvals and must not carry the old request key forward.
      setPublished(null);
      resetReview();
      scanStore.refresh();
    }
  };

  const revoke = async () => {
    if (!published || busy) return;
    setBusy(true); setError(null);
    const answer = await unpublishArtifactSnapshot(props.client, published.snapshotId);
    setBusy(false);
    if (answer.ok) { setPublished(answer.value); setCopied(false); props.onChanged?.(); } else setError(answer);
  };

  const open = async () => {
    if (!published || published.state !== "active") return;
    if (published.visibility !== "private_owner_only" && published.url) { openExternal(published.url); return; }
    setBusy(true);
    const answer = await openPublishedApp(props.client, published.snapshotId);
    setBusy(false);
    if (answer.ok) openExternal(answer.value.url); else setError(answer);
  };

  const copy = async () => {
    if (!published || published.visibility === "private_owner_only" || !published.url) return;
    try { await navigator.clipboard.writeText(published.url); setCopied(true); }
    catch { setError({ ok: false, code: "unavailable", reason: "copy_failed", message: "copy failed", retryable: false }); }
  };

  const visibilityDescription = visibility === "private_owner_only"
    ? t("artifacts.publish.visibility.privateDescription")
    : visibility === "passcode_protected" ? t("artifacts.publish.visibility.passcodeDescription") : t("artifacts.publish.visibility.linkDescription");

  return (
    <Dialog open={props.open} onOpenChange={(open) => { if (!open && !busy) props.onClose(); }}>
      <DialogPopup className="publish-review-dialog" data-publish-review="">
        <DialogHeader>
          <DialogTitle>{published ? t("artifacts.publish.successTitle") : t("artifacts.publish.reviewTitle")}</DialogTitle>
          <DialogDescription>{published ? t("artifacts.publish.successDescription") : t("artifacts.publish.reviewDescription", { version: props.version })}</DialogDescription>
        </DialogHeader>
        <DialogPanel className="publish-review-panel">
          {published ? (
            <div className="publish-success" data-publish-success={published.state}>
              <strong>{published.title}</strong>
              {published.visibility !== "private_owner_only" && published.url ? <div className="publish-url-row"><input data-published-url="" readOnly value={published.url} aria-label={t("artifacts.publish.urlLabel")} /><Button type="button" variant="outline" onClick={() => void copy()}>{t(copied ? "artifacts.actions.copied" : "artifacts.publish.copyLink")}</Button></div> : null}
              {published.state === "active" ? <Button type="button" variant="outline" onClick={() => void open()} disabled={busy}>{t("artifacts.publish.open")}</Button> : <p role="status">{t("artifacts.publish.revoked")}</p>}
            </div>
          ) : (
            <>
              <div className="publish-review-fields">
                <label><span>{t("artifacts.publish.visibility.label")}</span><select data-publish-visibility="" value={visibility} disabled={loading || busy} onChange={(e) => { setVisibility(e.target.value as ArtifactPublishVisibility); resetReview(); }}>
                  <option value="private_owner_only">{t("artifacts.publish.visibility.private")}</option>
                  <option value="anyone_with_link">{t("artifacts.publish.visibility.link")}</option>
                  <option value="passcode_protected">{t("artifacts.publish.visibility.passcode")}</option>
                </select><small>{visibilityDescription}</small></label>
                {visibility === "passcode_protected" ? <label><span>{t("artifacts.publish.passcodeLabel")}</span><Input nativeInput data-publish-passcode="" type="password" autoComplete="new-password" value={passcode} onChange={(e) => setPasscode(e.target.value)} aria-invalid={!passcodeValid} aria-describedby="publish-passcode-help" /><small id="publish-passcode-help">{t("artifacts.publish.passcodeHelp")}</small></label> : null}
                <label><span>{t("artifacts.publish.expiryLabel")}</span><select data-publish-expiry="" value={days} disabled={loading || busy} onChange={(e) => { setDays(Number(e.target.value) as (typeof EXPIRY_DAYS)[number]); resetReview(); }}>{EXPIRY_DAYS.map((value) => <option key={value} value={value}>{t("artifacts.publish.expiryDays", { count: value })}</option>)}</select></label>
              </div>
              {loading ? <p role="status">{t("artifacts.publish.scanning")}</p> : null}
              {challenge ? <div className="publish-review-summary">
                <dl><div><dt>{t("artifacts.publish.destination")}</dt><dd>{challenge.uploadDestination}</dd></div><div><dt>{t("artifacts.publish.size")}</dt><dd>{formatBytes(challenge.publishedBytes)}</dd></div><div><dt>{t("artifacts.publish.quota")}</dt><dd>{t("artifacts.publish.quotaValue", { apps: challenge.quota.apps, appsMax: challenge.quota.appsMax, bytes: formatBytes(challenge.quota.bytes), bytesMax: formatBytes(challenge.quota.bytesMax) })}</dd></div></dl>
                {challenge.findings.length === 0 ? <p className="publish-clean" role="status">{t("artifacts.publish.noFindings")}</p> : <div className="publish-findings"><h3>{t("artifacts.publish.findingsTitle")}</h3><ul>{challenge.findings.map((finding, index) => <li key={`${finding.field}:${finding.line}:${index}`}><span>{t(`artifacts.publish.field.${finding.field}`)}</span><span>{t("artifacts.publish.line", { line: finding.line })}</span><span>{t(finding.kind === "secret" ? "artifacts.publish.finding.secret" : "artifacts.publish.finding.localPath")}</span></li>)}</ul></div>}
                {challenge.secretFindingsPresent ? <p className="publish-secret-refusal" role="alert">{t("artifacts.publish.secretRefusal")}</p> : null}
                {needsPathApproval ? <div className="publish-path-review"><ul>{challenge.localPathPreview.map((path) => <li key={path}>{path}</li>)}</ul><label><input data-approve-local-paths="" type="checkbox" checked={approveLocalPaths} onChange={(e) => setApproveLocalPaths(e.target.checked)} />{t("artifacts.publish.approvePaths")}</label></div> : null}
                {redactedConfirm ? <div className="publish-redacted-confirm" role="alert"><p>{t("artifacts.publish.redactedConfirm")}</p><Button type="button" variant="destructive" disabled={busy || !passcodeValid || (needsPathApproval && !approveLocalPaths)} onClick={() => void submit(true)}>{t("artifacts.publish.confirmRedacted")}</Button></div> : null}
              </div> : null}
            </>
          )}
          {displayError ? <p className="publish-error" role="alert">{t(errorKey(displayError))}{displayError.reason === null || errorKey(displayError) === "artifacts.publish.error.failed" ? " " + displayError.message : ""}</p> : null}
        </DialogPanel>
        <DialogFooter>
          <Button type="button" variant="outline" disabled={busy} onClick={props.onClose}>{t("artifacts.actions.cancel")}</Button>
          {published?.state === "active" ? <Button type="button" variant="destructive-outline" disabled={busy} onClick={() => void revoke()}>{t("artifacts.publish.revoke")}</Button> : null}
          {!published && challenge?.secretFindingsPresent && !redactedConfirm ? <Button type="button" variant="outline" disabled={busy} onClick={() => setRedactedConfirm(true)}>{t("artifacts.publish.redactedAction")}</Button> : null}
          {!published && !redactedConfirm ? <Button type="button" disabled={!canPublish} onClick={() => void submit(false)}>{t(error?.reason === "publish_unavailable" ? "artifacts.publish.retry" : "artifacts.publish.confirm")}</Button> : null}
        </DialogFooter>
      </DialogPopup>
    </Dialog>
  );
}
