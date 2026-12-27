export const TOOL_BLOB_THRESHOLD = 2048;
export const MESSAGE_TEXT_CAP = 131072;
const TEXT_CAP = 4096;
const SUMMARY_CAP = 240;

function textCapForRole(role) {
  return role === "user" || role === "assistant" ? MESSAGE_TEXT_CAP : TEXT_CAP;
}

const DATA_URI_BASE64_RE = /data:image\/[a-zA-Z0-9.+-]+;base64,[A-Za-z0-9+/=]{32,}/g;
const LONG_BASE64_RE = /(?:^|[^A-Za-z0-9+/=])([A-Za-z0-9+/]{512,}={0,2})(?=$|[^A-Za-z0-9+/=])/g;

function utf8Bytes(text) {
  return Buffer.byteLength(text, "utf8");
}

function truncateText(text, maxChars) {
  if (typeof text !== "string") return "";
  if (text.length <= maxChars) return text;
  if (maxChars <= 1) return text.slice(0, maxChars);
  return `${text.slice(0, maxChars - 1)}…`;
}

function singleLineSummary(text, maxChars = SUMMARY_CAP) {
  if (typeof text !== "string" || text.length === 0) return "";
  const collapsed = text.replace(/\s+/g, " ").trim();
  return truncateText(collapsed, maxChars);
}

function makeBlobRef(byteOff, byteLen, payloadBytes) {
  return {
    offset: byteOff,
    length: byteLen,
    bytes: payloadBytes,
  };
}

/**
 * Strips inline base64 image data URIs and raw long base64 runs from text,
 * recording stripped image refs when data URIs are found.
 */
function stripInlineBase64(text, byteOff, byteLen, images) {
  if (typeof text !== "string" || text.length === 0) return "";
  let cleaned = text.replace(DATA_URI_BASE64_RE, (match) => {
    images.push({ blob: makeBlobRef(byteOff, byteLen, utf8Bytes(match)) });
    return "[image omitted]";
  });
  if (cleaned.length > 512) {
    cleaned = cleaned.replace(LONG_BASE64_RE, (full, b64) => {
      const prefix = full.slice(0, full.length - b64.length);
      return `${prefix}[base64 ${utf8Bytes(b64)} bytes omitted]`;
    });
  }
  return cleaned;
}

function safeJsonByteLength(value) {
  if (value == null) return 0;
  if (typeof value === "string") return utf8Bytes(value);
  try {
    return utf8Bytes(JSON.stringify(value));
  } catch {
    return 0;
  }
}

function parseMaybeJsonString(value) {
  if (typeof value !== "string") return value;
  const trimmed = value.trim();
  if (!(trimmed.startsWith("{") || trimmed.startsWith("[") || trimmed.startsWith('"'))) {
    return value;
  }
  try {
    return JSON.parse(trimmed);
  } catch {
    return value;
  }
}

function summarizeToolInput(input) {
  if (input == null) return "";
  if (typeof input === "string") return singleLineSummary(input);
  if (typeof input !== "object") return singleLineSummary(String(input));

  const preferredKeys = [
    "command",
    "CommandLine",
    "file_path",
    "notebook_path",
    "Path",
    "AbsolutePath",
    "TargetFile",
    "path",
    "pattern",
    "Query",
    "query",
    "url",
    "description",
    "toolSummary",
    "toolAction",
    "prompt",
    "skill",
    "subject",
    "action",
  ];
  for (const key of preferredKeys) {
    const val = input[key];
    if (typeof val === "string" && val.trim().length > 0) {
      const decoded = parseMaybeJsonString(val);
      return singleLineSummary(typeof decoded === "string" ? decoded : JSON.stringify(decoded));
    }
  }
  try {
    return singleLineSummary(JSON.stringify(input));
  } catch {
    return "";
  }
}

function extractUserRequestBody(content) {
  if (typeof content !== "string") return "";
  const trimmed = content.trim();
  if (!trimmed.startsWith("<USER_REQUEST>")) return trimmed;
  const afterOpen = trimmed.slice("<USER_REQUEST>".length);
  const closeIdx = afterOpen.indexOf("</USER_REQUEST>");
  if (closeIdx < 0) return afterOpen.trim();
  return afterOpen.slice(0, closeIdx).trim();
}

function extractSystemMessageBody(content) {
  if (typeof content !== "string") return "";
  let body = content;
  const openIdx = body.indexOf("<SYSTEM_MESSAGE>\n");
  if (openIdx >= 0) {
    body = body.slice(openIdx + "<SYSTEM_MESSAGE>\n".length);
    const closeIdx = body.lastIndexOf("</SYSTEM_MESSAGE>");
    if (closeIdx >= 0) body = body.slice(0, closeIdx);
  }
  body = body.replace(/^\n+/, "");
  if (body.startsWith("[Message]")) {
    const marker = " content=";
    const contentIdx = body.indexOf(marker);
    if (contentIdx >= 0 && !body.slice(0, contentIdx).includes("\n")) {
      return body.slice(contentIdx + marker.length);
    }
  }
  return body;
}

const AGY_STEP_TYPES = new Set([
  "USER_INPUT",
  "PLANNER_RESPONSE",
  "GENERIC",
  "SYSTEM_MESSAGE",
  "CHECKPOINT",
  "ERROR_MESSAGE",
  "EPHEMERAL_MESSAGE",
]);

function isAntigravityRecord(record) {
  return (
    typeof record.step_index === "number" ||
    (typeof record.type === "string" && AGY_STEP_TYPES.has(record.type)) ||
    typeof record.created_at === "string"
  );
}

function compactAntigravityRecord(record, seq, byteOff, byteLen) {
  const type = typeof record.type === "string" ? record.type : "STEP";
  const ts = typeof record.created_at === "string" ? record.created_at : null;
  const tools = [];
  const images = [];
  const textParts = [];

  if (Array.isArray(record.media)) {
    for (const item of record.media) {
      if (!item || typeof item !== "object") continue;
      const bytes = safeJsonByteLength(item.data ?? item.uri ?? item);
      const ref = { blob: makeBlobRef(byteOff, byteLen, bytes) };
      if (typeof item.mime_type === "string" && item.mime_type.length > 0) {
        ref.mimeType = item.mime_type;
      }
      if (typeof item.uri === "string" && item.uri.length > 0 && !item.uri.startsWith("data:")) {
        ref.uri = item.uri;
      }
      images.push(ref);
    }
  }

  let role = "system";
  if (type === "USER_INPUT") {
    role = "user";
    const req = extractUserRequestBody(typeof record.content === "string" ? record.content : "");
    if (req) textParts.push(stripInlineBase64(req, byteOff, byteLen, images));
  } else if (type === "PLANNER_RESPONSE") {
    role = "assistant";
    if (typeof record.content === "string" && record.content.length > 0) {
      textParts.push(stripInlineBase64(record.content, byteOff, byteLen, images));
    }
    if (Array.isArray(record.tool_calls)) {
      for (const call of record.tool_calls) {
        if (!call || typeof call !== "object") continue;
        const name = typeof call.name === "string" ? call.name : "tool";
        const argsBytes = safeJsonByteLength(call.args);
        const summary = stripInlineBase64(summarizeToolInput(call.args), byteOff, byteLen, images);
        const toolEntry = { name, summary };
        if (argsBytes > TOOL_BLOB_THRESHOLD) {
          toolEntry.blob = makeBlobRef(byteOff, byteLen, argsBytes);
        }
        tools.push(toolEntry);
      }
    }
  } else if (type === "GENERIC") {
    role = "tool";
    const rawContent = typeof record.content === "string" ? record.content : "";
    const contentBytes = utf8Bytes(rawContent);
    const cleaned = stripInlineBase64(rawContent, byteOff, byteLen, images);
    if (contentBytes > TOOL_BLOB_THRESHOLD) {
      const summary = singleLineSummary(cleaned);
      textParts.push(summary);
      tools.push({
        name: "result",
        summary,
        blob: makeBlobRef(byteOff, byteLen, contentBytes),
      });
    } else if (cleaned) {
      textParts.push(cleaned);
    }
  } else if (type === "SYSTEM_MESSAGE") {
    role = "system";
    const rawContent = typeof record.content === "string" ? record.content : "";
    const body = extractSystemMessageBody(rawContent);
    const cleaned = stripInlineBase64(body, byteOff, byteLen, images);
    if (utf8Bytes(body) > TOOL_BLOB_THRESHOLD) {
      const summary = singleLineSummary(cleaned);
      textParts.push(summary);
      tools.push({
        name: "system",
        summary,
        blob: makeBlobRef(byteOff, byteLen, utf8Bytes(body)),
      });
    } else if (cleaned) {
      textParts.push(cleaned);
    }
  } else if (type === "ERROR_MESSAGE") {
    role = "system";
    const errText = typeof record.error === "string" ? record.error : typeof record.content === "string" ? record.content : "";
    if (errText) textParts.push(stripInlineBase64(errText, byteOff, byteLen, images));
  } else {
    role = "system";
    const body = typeof record.content === "string" ? record.content : "";
    if (body) textParts.push(stripInlineBase64(body, byteOff, byteLen, images));
  }

  const text = truncateText(textParts.join("\n"), textCapForRole(role));
  return {
    seq,
    byteOff,
    byteLen,
    type,
    role,
    ts,
    text,
    tools,
    images,
  };
}

function extractImageBlockBytes(block) {
  if (!block || typeof block !== "object") return 0;
  if (typeof block.source?.data === "string") return utf8Bytes(block.source.data);
  if (typeof block.data === "string") return utf8Bytes(block.data);
  if (typeof block.inline_data?.data === "string") return utf8Bytes(block.inline_data.data);
  if (typeof block.image_url?.url === "string" && block.image_url.url.startsWith("data:")) {
    return utf8Bytes(block.image_url.url);
  }
  return safeJsonByteLength(block);
}

function compactClaudeContentBlocks(blocks, byteOff, byteLen, textParts, tools, images) {
  for (const block of blocks) {
    if (!block || typeof block !== "object") continue;
    const bType = block.type;
    if (bType === "text" || bType === "input_text" || bType === "output_text") {
      if (typeof block.text === "string" && block.text.length > 0) {
        const cleaned = stripInlineBase64(block.text, byteOff, byteLen, images);
        if (utf8Bytes(block.text) > MESSAGE_TEXT_CAP) {
          textParts.push(truncateText(cleaned, MESSAGE_TEXT_CAP));
        } else {
          textParts.push(cleaned);
        }
      }
    } else if (bType === "image" || bType === "input_image") {
      images.push({ blob: makeBlobRef(byteOff, byteLen, extractImageBlockBytes(block)) });
    } else if (bType === "tool_use" || bType === "server_tool_use") {
      const name = typeof block.name === "string" ? block.name : "tool";
      const inputBytes = safeJsonByteLength(block.input);
      const summary = stripInlineBase64(summarizeToolInput(block.input), byteOff, byteLen, images);
      const toolEntry = { name, summary };
      if (inputBytes > TOOL_BLOB_THRESHOLD) {
        toolEntry.blob = makeBlobRef(byteOff, byteLen, inputBytes);
      }
      tools.push(toolEntry);
    } else if (bType === "tool_result") {
      let resultText = "";
      let resultBytes = 0;
      if (typeof block.content === "string") {
        resultBytes = utf8Bytes(block.content);
        resultText = stripInlineBase64(block.content, byteOff, byteLen, images);
      } else if (Array.isArray(block.content)) {
        resultBytes = safeJsonByteLength(block.content);
        const nestedTexts = [];
        for (const sub of block.content) {
          if (!sub || typeof sub !== "object") continue;
          if (sub.type === "text" && typeof sub.text === "string") {
            nestedTexts.push(stripInlineBase64(sub.text, byteOff, byteLen, images));
          } else if (sub.type === "image") {
            images.push({ blob: makeBlobRef(byteOff, byteLen, extractImageBlockBytes(sub)) });
          }
        }
        resultText = nestedTexts.join("\n");
      } else if (block.content != null) {
        resultBytes = safeJsonByteLength(block.content);
        resultText = stripInlineBase64(JSON.stringify(block.content), byteOff, byteLen, images);
      }
      const summary = singleLineSummary(resultText);
      const toolEntry = { name: "tool_result", summary };
      if (resultBytes > TOOL_BLOB_THRESHOLD) {
        toolEntry.blob = makeBlobRef(byteOff, byteLen, resultBytes);
      }
      tools.push(toolEntry);
    }
  }
}

function compactClaudeOrGenericRecord(record, seq, byteOff, byteLen) {
  const type = typeof record.type === "string" ? record.type : "record";
  const ts =
    typeof record.timestamp === "string"
      ? record.timestamp
      : typeof record.ts === "string"
        ? record.ts
        : null;
  const tools = [];
  const images = [];
  const textParts = [];

  let role = "system";
  if (type === "user" || type === "assistant") {
    role = typeof record.message?.role === "string" ? record.message.role : type;
  } else if (typeof record.role === "string") {
    role = record.role;
  } else if (typeof record.message?.role === "string") {
    role = record.message.role;
  }

  const msgContent = record.message?.content ?? record.content;
  if (typeof msgContent === "string") {
    const cleaned = stripInlineBase64(msgContent, byteOff, byteLen, images);
    if (utf8Bytes(msgContent) > TOOL_BLOB_THRESHOLD && type !== "user" && type !== "assistant") {
      const summary = singleLineSummary(cleaned);
      textParts.push(summary);
      tools.push({
        name: type,
        summary,
        blob: makeBlobRef(byteOff, byteLen, utf8Bytes(msgContent)),
      });
    } else {
      textParts.push(cleaned);
    }
  } else if (Array.isArray(msgContent)) {
    compactClaudeContentBlocks(msgContent, byteOff, byteLen, textParts, tools, images);
  }

  if (record.toolUseResult != null) {
    const turBytes = safeJsonByteLength(record.toolUseResult);
    if (turBytes > TOOL_BLOB_THRESHOLD) {
      const existingResultTool = tools.find((tool) => tool.name === "tool_result");
      if (existingResultTool) {
        if (!existingResultTool.blob || turBytes > existingResultTool.blob.bytes) {
          existingResultTool.blob = makeBlobRef(byteOff, byteLen, turBytes);
        }
      } else {
        const preview = summarizeToolInput(record.toolUseResult);
        tools.push({
          name: "tool_result",
          summary: preview,
          blob: makeBlobRef(byteOff, byteLen, turBytes),
        });
      }
    }
  }

  if (textParts.length === 0) {
    const metaText =
      record.customTitle ??
      record.aiTitle ??
      record.summary ??
      record.prompt ??
      record.error ??
      null;
    if (typeof metaText === "string" && metaText.length > 0) {
      textParts.push(stripInlineBase64(metaText, byteOff, byteLen, images));
    }
  }

  const text = truncateText(textParts.join("\n"), textCapForRole(role));
  return {
    seq,
    byteOff,
    byteLen,
    type,
    role,
    ts,
    text,
    tools,
    images,
  };
}

/**
 * Compacts one parsed JSONL transcript object into a small row with blob refs
 * for stripped base64 images and tool inputs/results > 2 KB.
 */
export function compactTranscriptRecord(record, seq, byteOff, byteLen) {
  if (!record || typeof record !== "object") return null;
  if (isAntigravityRecord(record)) {
    return compactAntigravityRecord(record, seq, byteOff, byteLen);
  }
  return compactClaudeOrGenericRecord(record, seq, byteOff, byteLen);
}
