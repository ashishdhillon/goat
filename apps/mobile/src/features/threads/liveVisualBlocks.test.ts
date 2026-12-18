import { describe, expect, it } from "vite-plus/test";
import {
  MAX_GENUI_CARDS_PER_MESSAGE,
  MAX_GENUI_SOURCE_BYTES_PER_MESSAGE,
  splitLiveVisualBlocks,
} from "./liveVisualBlocks";

function fence(code: string, language = "genui", title?: string): string {
  return `\`\`\`${language}${title ? ` title="${title}"` : ""}\n${code}\n\`\`\``;
}

describe("GenUI live visual splitting", () => {
  it("matches both web fence names and keeps streaming and source-offset metadata", () => {
    const input = `Before\n${fence('{"version":1}', "interactive-card", "Release")}\nAfter`;
    expect(splitLiveVisualBlocks(input, true)).toEqual([
      { kind: "markdown", markdown: "Before\n", sourceOffset: 0 },
      {
        kind: "genui",
        code: '{"version":1}',
        language: "interactive-card",
        title: "Release",
        closed: true,
        isFinal: true,
        sourceOffset: 7,
      },
      { kind: "markdown", markdown: "After", sourceOffset: input.length - 5 },
    ]);

    const streaming = "```genui\n{\"version\":1";
    expect(splitLiveVisualBlocks(streaming, true)[0]).toMatchObject({
      kind: "genui",
      closed: false,
      isFinal: false,
      code: '{"version":1',
    });
  });

  it("leaves a GenUI example inside a longer outer fence as Markdown", () => {
    const input = `\`\`\`\`markdown\n${fence("{}")}\n\`\`\`\``;
    expect(splitLiveVisualBlocks(input)).toEqual([
      { kind: "markdown", markdown: input, sourceOffset: 0 },
    ]);
  });

  it("renders at most eight cards and returns the ninth to a read-only Markdown code block", () => {
    const input = Array.from({ length: MAX_GENUI_CARDS_PER_MESSAGE + 1 }, (_, index) => fence(`{"card":${index}}`)).join("\n");
    const segments = splitLiveVisualBlocks(input);
    expect(segments.filter((segment) => segment.kind === "genui")).toHaveLength(8);
    const last = segments.at(-1);
    expect(last).toMatchObject({ kind: "markdown" });
    expect(last?.kind === "markdown" && last.markdown).toContain('```genui\n{"card":8}\n```');
  });

  it("caps aggregate GenUI source at 256 KiB of UTF-8 bytes", () => {
    const first = "a".repeat(MAX_GENUI_SOURCE_BYTES_PER_MESSAGE - 3);
    const input = `${fence(first)}\n${fence("bbbb")}`;
    const segments = splitLiveVisualBlocks(input);
    expect(segments[0]).toMatchObject({ kind: "genui", code: first });
    expect(segments.at(-1)).toMatchObject({ kind: "markdown" });

    const multibyte = "가".repeat(87_382);
    expect(multibyte.length).toBeLessThan(MAX_GENUI_SOURCE_BYTES_PER_MESSAGE);
    expect(new TextEncoder().encode(multibyte).byteLength).toBeGreaterThan(MAX_GENUI_SOURCE_BYTES_PER_MESSAGE);
    expect(splitLiveVisualBlocks(fence(multibyte))).toEqual([
      { kind: "markdown", markdown: fence(multibyte), sourceOffset: 0 },
    ]);
  });
});
