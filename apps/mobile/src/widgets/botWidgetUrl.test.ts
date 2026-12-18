import { describe, expect, it } from "vite-plus/test";

import { botWidgetUrl } from "./botWidgetUrl";

describe("botWidgetUrl", () => {
  it.each([
    "goat2://bots/main",
    "goat2://threads/thr_123-ABC",
    "goat2:bots/main",
    "goat2:/bots/main",
    "goat2:///bots/main",
    `goat2://bots/${"a".repeat(128)}`,
  ])("accepts an exact GOAT bot or thread route: %s", (url) => {
    expect(botWidgetUrl(url)).toBe(url);
  });

  it.each([
    "",
    "bots/main",
    "GOAT2://bots/main",
    "Goat2://bots/main",
    "https://bots/main",
    "javascript:alert(1)",
    " goat2://bots/main",
    "goat2://bots/main ",
    "goat2://bots",
    "goat2://bots/",
    "goat2://bots/main/extra",
    "goat2://bots//main",
    "goat2:////bots/main",
    "goat2://other/main",
    "goat2://bots/main?x=1",
    "goat2://bots/main?",
    "goat2://bots/main#fragment",
    "goat2://bots/main#",
    "goat2://user@bots/main",
    "goat2://bots:443/main",
    "goat2://bots/%2F",
    "goat2://bots/%5c",
    "goat2://bots/a%2Fb",
    "goat2://bots/a.b",
    "goat2://bots/a b",
    "goat2://bots/\u0000",
    `goat2://bots/${"a".repeat(129)}`,
  ])("rejects anything outside the strict route: %j", (url) => {
    expect(botWidgetUrl(url)).toBe("");
  });
});
