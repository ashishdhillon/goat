# 2026-12-19 · goat2_nt_android_a12_renderers_artifacts

Lane A12 of the GOAT 2 native Android port: rich rendering and artifacts. Base `origin/goat2_native_android_trunk`
(67b5a7b11) with lane A1's navigator (`origin/goat2_nt_android_a1_shell_nav`, 98ae355bd) merged in.

## Scope

Pass-2 rows U2-30, U3-24, U3-25, U3-26, U3-27, U3-41 (pass-1 TICKET-47, TICKET-48, the artifacts half of
TICKET-11 and the attachment/lightbox half of TICKET-46).

## Plan

| Step | Owner | Files | RN truth |
|---|---|---|---|
| Host calls + preview data | coordinator | core/GoatRichContentHost.kt, RichContentModels.kt, PreviewRichContentHost.kt, PreviewArtifactFixtures.kt | artifactsClient.ts, turnArtifactCards.logic.ts, MessageAttachments.tsx, McpAppWebView.tsx |
| Markdown document, fence dispatch, artifact chips, routes, sharing | coordinator | features/richcontent/{markdown/*, TurnArtifactChips.kt, RichContentDestinations.kt, RichContentSharing.kt, RichContentScope.kt} | AssistantMarkdownBlocks.tsx, EnrichedMarkdownText.tsx, TurnArtifactChip.tsx, Stack.tsx:667, 963, 972 |
| Artifacts browser + viewer | worker W1 | features/artifacts/* | ArtifactsBrowser.tsx, ArtifactViewerScreen.tsx, artifactsModel.ts, artifactsCache.ts |
| live-html visual + expand sheet + error banner | worker W2 | features/richcontent/livehtml/* | liveVisualBlocks.ts, LiveVisualWebView.tsx |
| chart-json card | worker W3 | features/richcontent/chart/* | NativeChartCard.tsx, @goat2/shared chartJson |
| code fence colour + mermaid | worker W4 | features/richcontent/code/*, mermaid/* | codeBlockMarkdown.ts, CodeBlockFrame.tsx, HighlightedCodeBlock.tsx, MermaidCodeBlock.tsx |
| markdown images, attachments, gallery, PDF, attachment screen | worker W5 | features/richcontent/media/* | useThreadFeedMarkdown.tsx:396-470, MessageAttachments.tsx, MessageAttachmentImage.tsx, AttachmentFileScreen.tsx |
| MCP app full screen | worker W6 | features/mcpapp/* | McpAppFullscreenScreen.tsx, McpAppWebView.tsx |
| Evidence, review, PR | coordinator | testPreviewDebug/.../contactsheet/RichContentEvidenceTest.kt | |

## Results

Code head `a234849ad`: the review-passed code `c5aa662799`, the trunk merged in (conflicts only in the route registration and
the manifest, both sides kept), the live-html theme test following the trunk palette change, and plain-text
rendering for markdown links the app cannot open.

- Built as planned: the coordinator's base layer and six worker slices (Antigravity `gemini-4-neon`), then
  three fix slices from review (`gemini-4-neon`) and coordinator fixes.
- Reviews: three Codex `gpt-6.1-terra` (high) reviewers, one per area, none of which wrote code. Artifacts,
  markdown and host: FAIL, FAIL, FAIL, PASS (round 4). live-html and MCP app: FAIL, FAIL, PASS (round 3).
  Chart, code, mermaid and media: FAIL in rounds 1-7, PASS in round 8.
- Review fixes, each with a regression test that failed first where the bug was in logic:
  - mermaid: nodes and edges capped at mermaid's defaults (500 edges) before the grouped product is built,
    parse and layout on `Dispatchers.Default` with a 64-entry cache like RN.
  - PDF: page bitmaps capped per side and in total, one structured owner for renderer, descriptor and temp
    file, close serialized with page rendering, double-tap and pinch zoom, links (platform API on 35+, a
    bounded reader for object streams and classic objects below 35, a notice when that reader could not read
    the whole file), links as TalkBack buttons, `HostMediaPayload.sourceUrl` for relative links and `#page`.
  - artifacts: a late answer for an artifact that is no longer open changes only data, never the open one's
    action state or text read (RN has the same races, ArtifactsBrowser.tsx:457-527, fixed here on purpose).
  - sharing: each shared file stays readable for an hour (at most eight kept), instead of being deleted by the
    next share.
  - MCP app: CSP `frameDomains` carried from the host and allowed the way RN does on Android.
- Decisions:
  - `ArtifactNoticeOverlay` is drawn once over the stack in `WorkspaceShell`, as RN mounts `ArtifactNotice`
    in `AdaptiveWorkspaceLayout` (Stack.tsx:587), 96dp above the bottom.
  - Host calls default to "not attached": the trunk has no bound core client (`UnboundGoatCoreClient` for every
    surface); `PreviewRichContentHost` answers them on demo data.
- Proof (observed at `a234849ad`, `--rerun-tasks`, one flavor at a time): `:app:testPreviewDebugUnitTest`, `:app:testDevDebugUnitTest` and `:app:testProductionDebugUnitTest` 891 tests each, 0 failed, 1 skipped (the trunk's `Wave12GHeadlessRenderTest`), `:app:assemblePreviewDebug` passed,
  `:app:contactSheetPreviewDebug --tests '*RichContentEvidenceTest'` passed (32 PNGs, Light and Dark,
  build/outputs/a12-evidence), `node scripts/check-discipline.ts` 0 findings.
- Emulator (goat-dev, Android 15): the preview debug APK of `bcfd288ed` installed and the demo launch ran. No A12
  screen has an in-app entry yet (Library body is A2, the feed is A3, and `MainActivity` does not open launch
  links), so the A12 screens are headless only. Phone Use could not drive the emulator: ref taps on the Library tab
  returned `unknown_outcome` (`unknown_action_effect`) with the screen unchanged, and a coordinate tap was refused
  unsent (`phone_refused`, `unimplemented`); no adb input was used instead.
  WebViews do not draw under Robolectric, so live-html, sandboxed HTML/SVG artifacts and the MCP app are
  covered by unit tests only, and the live-html shot shows only the card chrome.
- Open:
  - Hooks for lane A2 (Library Artifacts segment) and lane A3 (feed), listed in the PR body.
  - Below API 35, PDFs over 20 MiB, encrypted PDFs and object streams with other filters show the "some links
    can't be opened here" notice. Full parity needs a PDF engine dependency or an owner decision.
  - Not ported: RN's file links inside artifact markdown (`openGoatBotFileLink`); such links render as plain text.
