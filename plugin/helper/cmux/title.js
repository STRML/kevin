// The name an alert gives a cmux pane: the title the app's row shows for it,
// which is cmux's terminal title without the status glyphs an Agent puts in front
// (TerminalTitleGlyphs.strip). It travels only inside the sealed envelope.

import { fitName, plainName } from "../shared/notification-detail.js";

const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const SPARK_FRAMES = new Set([0x2722, 0x2731, 0x2733, 0x2736, 0x273b, 0x273d]);

function isStatusGlyph(grapheme) {
  const scalars = [...grapheme];
  if (scalars.length !== 1) return false;
  const code = scalars[0].codePointAt(0);
  return (
    (code >= 0x2800 && code <= 0x28ff) ||
    (code >= 0x25d0 && code <= 0x25d3) ||
    (code >= 0x25cb && code <= 0x25cf) ||
    SPARK_FRAMES.has(code)
  );
}

function withoutLeadingGlyphs(title) {
  const graphemes = [...segmenter.segment(title)].map(({ segment }) => segment);
  const first = graphemes.findIndex((grapheme) => !isStatusGlyph(grapheme) && grapheme.trim() !== "");
  return first < 0 ? "" : graphemes.slice(first).join("");
}

const same = (a, b) => typeof b === "string" && a.toLowerCase() === plainName(b).toLowerCase();

/** The pane's own name, or null when there is none worth showing beside the agent `label` and `folder`. */
export function cmuxAlertName({ title, label, folder }) {
  if (typeof title !== "string") return null;
  const whole = plainName(withoutLeadingGlyphs(title));
  if (whole === "" || same(whole, label) || same(whole, folder)) return null;
  return fitName(whole) || null;
}
