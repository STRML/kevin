// What a notification says beyond the Agent's status: `detail`, the one optional
// member of the v1 plaintext after `title`. It travels only inside the sealed
// envelope. The limits keep the largest push under APNs' 4096 bytes; the app
// may trim further and shows its plain wording for a detail it cannot read.

const KINDS = new Set(["question", "permission", "plan", "done", "error"]);
const HEAD = { graphemes: 100, bytes: 400 };
const TEXT = { graphemes: Infinity, bytes: 700 };
const OPTION = { graphemes: 60, bytes: 240 };
const OPTION_COUNT = 4;
// How far down a list the four are looked for.
const OPTIONS_SCANNED = 32;
const DETAIL_BYTES = 1500;
const ELLIPSIS = "…";
// Far past every limit, and short enough to segment at once.
const SCANNED_UNITS = 8000;

// Controls but the newline, bidi marks and overrides, and characters that show
// nothing. The joiners U+200C and U+200D stay: emoji and Persian need them.
const HIDDEN = /(?!\n)[\p{Cc}\u061C\u200B\u200E\u200F\u202A-\u202E\u2060\u2066-\u2069\uFEFF]/gu;
const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const sizeOf = (text) => Buffer.byteLength(text, "utf8");

function cleaned(value, { isOneLine }) {
  if (typeof value !== "string") return "";
  const text = value
    .slice(0, SCANNED_UNITS)
    .replace(/\p{Surrogate}/gu, "")
    .replace(/\r\n?|[\u2028\u2029]/g, "\n")
    .replace(/\t/g, " ")
    .replace(HIDDEN, "");
  return (isOneLine ? text.replace(/\s*\n\s*/g, " ") : text).trim();
}

/** `text` within `limit`, cut between graphemes, with an ellipsis where cut. */
function cut(text, limit) {
  const kept = [];
  let size = 0;
  for (const { segment } of segmenter.segment(text)) {
    size += sizeOf(segment);
    if (kept.length === limit.graphemes || size > limit.bytes) {
      while (kept.length > 0 && (kept.length >= limit.graphemes || sizeOf(kept.join("") + ELLIPSIS) > limit.bytes)) {
        kept.pop();
      }
      const start = kept.join("").trimEnd();
      return start === "" ? "" : `${start}${ELLIPSIS}`;
    }
    kept.push(segment);
  }
  return text;
}

const within = (value, limit, options = { isOneLine: true }) => cut(cleaned(value, options), limit);

const assembled = (k, head, text, options) => ({
  k,
  ...(head ? { head } : {}),
  ...(text ? { text } : {}),
  ...(options.length > 0 ? { opts: options } : {}),
});

const LINE = { graphemes: 240, bytes: 700 };
const NAME = { graphemes: 80, bytes: 320 };

/** `value` as a name of at most 80 graphemes on one line, stripped as a detail is, or "". */
export const fitName = (value) => within(value, NAME);

/** `value` on one line, stripped as a detail is, and not cut, so two names can be compared. */
export const plainName = (value) => cleaned(value, { isOneLine: true });

/** `value` as one line of at most 240 graphemes and 700 bytes, stripped as a detail is, or "". */
export const fitLine = (value) => within(value, LINE);

function usableOptions(values) {
  const options = [];
  const end = Array.isArray(values) ? Math.min(values.length, OPTIONS_SCANNED) : 0;
  for (let index = 0; index < end && options.length < OPTION_COUNT; index += 1) {
    const option = within(values[index], OPTION);
    if (option) options.push(option);
  }
  return options;
}

/**
 * `value` as a detail that may be sealed, or null for one of no known kind.
 * Over the byte limit, the text gives way first, then options from the last,
 * then the head.
 */
export function fitDetail(value) {
  const k = value?.k;
  if (!KINDS.has(k)) return null;
  let head = within(value.head, HEAD);
  const body = within(value.text, TEXT, { isOneLine: false });
  const options = usableOptions(value.opts);
  let text = body;
  const excess = () => sizeOf(JSON.stringify(assembled(k, head, text, options))) - DETAIL_BYTES;
  while (text !== "" && excess() > 0) {
    text = cut(body, { ...TEXT, bytes: sizeOf(text) - excess() });
  }
  while (options.length > 0 && excess() > 0) options.pop();
  while (head !== "" && excess() > 0) {
    head = cut(head, { ...HEAD, bytes: sizeOf(head) - excess() });
  }
  return assembled(k, head, text, options);
}
