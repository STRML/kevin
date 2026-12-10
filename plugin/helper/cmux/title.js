// The name an alert gives a cmux pane: the title the app's row shows for it,
// which is cmux's terminal title without the status glyphs an Agent puts in front
// (TerminalTitleGlyphs.strip). It travels only inside the sealed envelope.

import { fitName, plainName } from "../shared/notification-detail.js";

const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const SPARK_FRAMES = new Set([0x2722, 0x2726, 0x2727, 0x2731, 0x2733, 0x2736, 0x273b, 0x273d]);

function isAlwaysStatusGlyph(grapheme) {
  const scalars = [...grapheme];
  if (scalars.length !== 1) return false;
  const code = scalars[0].codePointAt(0);
  return (
    (code >= 0x2800 && code <= 0x28ff) ||
    (code >= 0x25d0 && code <= 0x25d3) ||
    (code >= 0x25f4 && code <= 0x25f7) ||
    (code >= 0x25cb && code <= 0x25cf) ||
    (SPARK_FRAMES.has(code) && code !== 0x2726 && code !== 0x2727)
  );
}

function isSeparatedStatusGlyph(grapheme) {
  const scalars = [...grapheme];
  if (scalars.length !== 1) return false;
  const code = scalars[0].codePointAt(0);
  return code === 0x00b7 || code === 0x25c7 || code === 0x2726 || code === 0x2727;
}

function isStatusGlyph(grapheme) {
  return isAlwaysStatusGlyph(grapheme) || isSeparatedStatusGlyph(grapheme);
}

function dropLeadingGlyphs(graphemes) {
  let i = 0;
  while (i < graphemes.length) {
    const g = graphemes[i];
    if (g.trim() === "" || isAlwaysStatusGlyph(g)) {
      i += 1;
      continue;
    }
    if (isSeparatedStatusGlyph(g)) {
      const next = graphemes[i + 1];
      if (next === undefined || next.trim() === "" || isStatusGlyph(next)) {
        i += 1;
        continue;
      }
    }
    break;
  }
  return graphemes.slice(i).join("");
}

function withoutLeadingGlyphs(title) {
  const graphemes = [...segmenter.segment(title)].map(({ segment }) => segment);
  const text = dropLeadingGlyphs(graphemes);
  const match = /^(OC \||π(?:-\S+)?)\s+(.+)$/u.exec(text);
  if (!match) return text;
  const [, prefix, tail] = match;
  const tailGraphemes = [...segmenter.segment(tail)].map(({ segment }) => segment);
  let i = 0;
  let dropped = false;
  while (i < tailGraphemes.length) {
    const g = tailGraphemes[i];
    if (isStatusGlyph(g)) {
      const next = tailGraphemes[i + 1];
      if (next === undefined || next.trim() === "" || isStatusGlyph(next)) {
        i += 1;
        dropped = true;
        while (i < tailGraphemes.length && tailGraphemes[i].trim() === "") i += 1;
        continue;
      }
    }
    break;
  }
  if (!dropped) return text;
  const rest = tailGraphemes.slice(i).join("");
  return rest ? `${prefix} ${rest}` : prefix;
}

const same = (a, b) => typeof b === "string" && a.toLowerCase() === plainName(b).toLowerCase();

/** The pane's own name, or null when there is none worth showing beside the agent `label` and `folder`. */
export function cmuxAlertName({ title, label, folder }) {
  if (typeof title !== "string") return null;
  const whole = plainName(withoutLeadingGlyphs(title));
  if (whole === "" || same(whole, label) || same(whole, folder)) return null;
  return fitName(whole) || null;
}
