import { goatBotSplitEyeArt, type GoatBotFaceState } from "@goat2/client-runtime/goatBot";
import { describe, expect, it } from "vite-plus/test";

import { goatBotSplitHeadArt } from "./goatBotFace3d";

// A Record forces this list to name every face state, so a new state fails typecheck here until the phone draws it.
const EVERY_STATE: Record<GoatBotFaceState, true> = {
  idle: true,
  reading: true,
  working: true,
  connecting: true,
  waiting: true,
  failed: true,
  finished: true,
  sleeping: true,
};
const STATES = Object.keys(EVERY_STATE) as GoatBotFaceState[];

describe("goatBotSplitHeadArt", () => {
  it.each(STATES)("draws %s with the same split eyes, accent and eye opacity as the shared web art", (state) => {
    const phone = goatBotSplitHeadArt(state);
    const shared = goatBotSplitEyeArt(state);
    expect(phone.left).toEqual({ eyes: shared.left.fill, strokes: shared.left.stroke });
    expect(phone.right).toEqual({ eyes: shared.right.fill, strokes: shared.right.stroke });
    expect(phone.accent).toBe(shared.accent);
    expect(phone.sleepMark).toBe(shared.sleepMark);
    expect(phone.eyesOpacity).toBe(shared.eyesOpacity);
  });

  it("draws connecting as two half-lidded eyes at 0.72 opacity with no strokes, accent or sleep mark", () => {
    const art = goatBotSplitHeadArt("connecting");
    expect(art.left.eyes).not.toBe("");
    expect(art.right.eyes).not.toBe("");
    expect(art.left.strokes).toBe("");
    expect(art.right.strokes).toBe("");
    expect(art.accent).toBeUndefined();
    expect(art.sleepMark).toBe(false);
    expect(art.eyesOpacity).toBe(0.72);
    expect(art.left.eyes).not.toBe(goatBotSplitHeadArt("idle").left.eyes);
  });
});
