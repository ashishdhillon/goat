import { useId, type CSSProperties, type KeyboardEvent } from "react";
import { FAINT, INK, MUTED, text } from "../../providers/ui.tsx";
import { INPUT_STYLE, SELECT_STYLE, SUBTLE_BOX_STYLE } from "../projects/styles.tsx";
import type { RoutinesCopy } from "./copy.ts";
import {
  WebhookBranchIcon,
  WebhookCodeIcon,
  WebhookHashIcon,
  WebhookKeyIcon,
  WebhookLinkIcon,
  WebhookShieldCheckIcon,
} from "./WebhookIcons.tsx";
import {
  WEBHOOK_PRESETS,
  type WebhookPresetId,
  type WebhookSignatureEncoding,
} from "./webhookPresets.ts";

export interface WebhookPresetPickerProps {
  readonly copy: RoutinesCopy;
  readonly selectedPreset: WebhookPresetId;
  readonly customHeader: string;
  readonly customPrefix: string;
  readonly customEncoding: WebhookSignatureEncoding;
  readonly headerError: string | null;
  readonly disabled?: boolean;
  readonly onSelectPreset: (preset: WebhookPresetId) => void;
  readonly onCustomHeaderChange: (value: string) => void;
  readonly onCustomPrefixChange: (value: string) => void;
  readonly onCustomEncodingChange: (value: WebhookSignatureEncoding) => void;
}

const PRESET_GRID: CSSProperties = {
  display: "grid",
  gridTemplateColumns: "repeat(auto-fit, minmax(240px, 1fr))",
  gap: 8,
};

const CUSTOM_FIELDS_GRID: CSSProperties = {
  display: "grid",
  gridTemplateColumns: "repeat(auto-fit, minmax(170px, 1fr))",
  gap: 10,
};

const FIELD_STYLE: CSSProperties = {
  display: "flex",
  flexDirection: "column",
  gap: 5,
  minWidth: 0,
};

function PresetIcon({ id }: { readonly id: WebhookPresetId }) {
  switch (id) {
    case "simple_url":
      return <WebhookLinkIcon size={15} />;
    case "bearer_token":
      return <WebhookKeyIcon size={15} />;
    case "github":
      return <WebhookBranchIcon size={15} />;
    case "slack":
      return <WebhookHashIcon size={15} />;
    case "standard_webhooks":
      return <WebhookShieldCheckIcon size={15} />;
    case "custom_hmac":
      return <WebhookCodeIcon size={15} />;
  }
}

export function WebhookPresetPicker({
  copy,
  selectedPreset,
  customHeader,
  customPrefix,
  customEncoding,
  headerError,
  disabled = false,
  onSelectPreset,
  onCustomHeaderChange,
  onCustomPrefixChange,
  onCustomEncodingChange,
}: WebhookPresetPickerProps) {
  const idPrefix = useId();
  const headerId = `${idPrefix}-custom-header`;
  const prefixId = `${idPrefix}-custom-prefix`;
  const encodingId = `${idPrefix}-custom-encoding`;

  const handlePresetKeyDown = (event: KeyboardEvent<HTMLButtonElement>, index: number) => {
    let nextIndex: number | null = null;
    if (event.key === "ArrowRight" || event.key === "ArrowDown") {
      nextIndex = (index + 1) % WEBHOOK_PRESETS.length;
    } else if (event.key === "ArrowLeft" || event.key === "ArrowUp") {
      nextIndex = (index - 1 + WEBHOOK_PRESETS.length) % WEBHOOK_PRESETS.length;
    } else if (event.key === "Home") {
      nextIndex = 0;
    } else if (event.key === "End") {
      nextIndex = WEBHOOK_PRESETS.length - 1;
    }
    if (nextIndex === null) return;
    const nextPreset = WEBHOOK_PRESETS[nextIndex];
    if (!nextPreset) return;
    event.preventDefault();
    onSelectPreset(nextPreset.id);
    const radios = event.currentTarget.parentElement?.querySelectorAll<HTMLButtonElement>('[role="radio"]');
    radios?.[nextIndex]?.focus();
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
      <div style={FIELD_STYLE}>
        <span style={text(12, INK, 500)}>{copy.webhook.presetFieldLabel}</span>
        <div
          role="radiogroup"
          aria-label={copy.webhook.presetFieldLabel}
          data-webhook-preset-picker=""
          style={PRESET_GRID}
        >
          {WEBHOOK_PRESETS.map((preset, index) => {
            const active = selectedPreset === preset.id;
            const meta = copy.webhook.presets[preset.id];
            return (
              <button
                key={preset.id}
                type="button"
                role="radio"
                aria-checked={active}
                tabIndex={active ? 0 : -1}
                disabled={disabled}
                data-webhook-preset={preset.id}
                className="rt-webhook-preset-card"
                onKeyDown={(event) => handlePresetKeyDown(event, index)}
                onClick={() => onSelectPreset(preset.id)}
              >
                <span
                  style={{
                    display: "inline-flex",
                    alignItems: "center",
                    gap: 7,
                    ...text(13, INK, active ? 600 : 500),
                  }}
                >
                  <span style={{ color: active ? INK : MUTED, flexShrink: 0 }}>
                    <PresetIcon id={preset.id} />
                  </span>
                  <span>{meta.label}</span>
                </span>
                <span style={{ ...text(12, MUTED), lineHeight: "17px" }}>{meta.description}</span>
              </button>
            );
          })}
        </div>
        <div style={text(12, FAINT)}>{copy.webhook.presetFieldHint}</div>
      </div>

      {selectedPreset === "custom_hmac" ? (
        <div data-webhook-custom-hmac="" style={SUBTLE_BOX_STYLE}>
          <div style={CUSTOM_FIELDS_GRID}>
            <div style={FIELD_STYLE}>
              <label htmlFor={headerId} style={text(12, INK, 500)}>
                {copy.webhook.customHeaderLabel}
              </label>
              <input
                id={headerId}
                name="webhookHeader"
                type="text"
                value={customHeader}
                disabled={disabled}
                placeholder={copy.webhookHeaderPlaceholder}
                aria-invalid={headerError !== null}
                aria-describedby={headerError ? `${headerId}-err` : undefined}
                onChange={(event) => onCustomHeaderChange(event.target.value)}
                style={INPUT_STYLE}
              />
              {headerError ? (
                <div
                  id={`${headerId}-err`}
                  role="alert"
                  style={text(12, "var(--signal-danger, var(--goat2-danger, #B51D2B))")}
                >
                  {headerError}
                </div>
              ) : null}
            </div>

            <div style={FIELD_STYLE}>
              <label htmlFor={prefixId} style={text(12, INK, 500)}>
                {copy.webhook.customPrefixLabel}
              </label>
              <input
                id={prefixId}
                name="webhookSignaturePrefix"
                type="text"
                value={customPrefix}
                disabled={disabled}
                placeholder={copy.webhook.customPrefixPlaceholder}
                onChange={(event) => onCustomPrefixChange(event.target.value)}
                style={INPUT_STYLE}
              />
            </div>

            <div style={FIELD_STYLE}>
              <label htmlFor={encodingId} style={text(12, INK, 500)}>
                {copy.webhook.customEncodingLabel}
              </label>
              <select
                className="goat2-select"
                id={encodingId}
                name="webhookSignatureEncoding"
                value={customEncoding}
                disabled={disabled}
                onChange={(event) =>
                  onCustomEncodingChange(event.target.value === "base64" ? "base64" : "hex")
                }
                style={{ ...SELECT_STYLE, height: 32, padding: "5px 28px 5px 9px" }}
              >
                <option value="hex">{copy.webhook.encodingHex}</option>
                <option value="base64">{copy.webhook.encodingBase64}</option>
              </select>
            </div>
          </div>
        </div>
      ) : null}
    </div>
  );
}
