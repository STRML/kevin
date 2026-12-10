import Foundation

/// Asks omp on the Host how large a model's context window is (#325).
///
/// The session file names the model (`provider` and `model` on each
/// assistant turn) but not its window; omp keeps that in its model registry,
/// which `omp models ls <selector> --json` prints. The pattern is a substring
/// filter, so `gpt-6-astra` also lists `devin/gpt-6-astra`; the answer is
/// taken from the entry whose `selector` matches exactly.
enum AgentModelProbe {
    /// `provider/model` as omp spells it. Only these characters occur in
    /// omp's selectors; anything else is refused before it reaches a shell.
    static func isValidSelector(_ selector: String) -> Bool {
        !selector.isEmpty && selector.count <= 200
            && selector.contains("/")
            && selector.unicodeScalars.allSatisfy { scalar in
                scalar.properties.isAlphabetic && scalar.isASCII
                    || ("0"..."9").contains(scalar)
                    || "._:/-+@".unicodeScalars.contains(scalar)
            }
    }

    /// The exec command, run under `/bin/sh` with the extra prefixes so a
    /// mise-managed omp is found from a non-interactive shell (#293), the
    /// way a bare `herdr` is. `nil` for a selector that cannot be quoted.
    static func command(selector: String) -> String? {
        guard isValidSelector(selector) else { return nil }
        return "/bin/sh -c '\(HerdrHostPath.pathExport); "
            + "exec omp models ls \(selector) --json'"
    }

    /// The window of the entry whose `selector` matches exactly, or `nil`
    /// when the output names no such model or is not omp's.
    static func contextWindow(in output: Data, selector: String) -> Int? {
        guard
            let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
            let models = object["models"] as? [[String: Any]],
            let match = models.first(where: { $0["selector"] as? String == selector }),
            let window = match["contextWindow"] as? NSNumber
        else { return nil }
        let value = window.doubleValue
        guard value.isFinite, value >= 1, value <= Double(Int32.max) else { return nil }
        return Int(value)
    }
}

/// Summarizes an omp JSONL session file directly on the Host so opening a
/// multi-megabyte session reports final totals in one round trip instead of
/// streaming and replaying the entire file from byte 0 over SFTP.
enum AgentSessionUsageProbe {
    /// Mirrors `AgentSessionUsage.fold(line:)` on the Host and prints one JSON
    /// line with the exact byte offset through the last complete newline.
    private static let pythonScript = #"""
import json, math, os, sys
p = sys.argv[1]
def num(v):
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    f = float(v)
    return f if math.isfinite(f) else None
def to_int(v):
    f = num(v)
    if f is None or f < -9223372036854775808 or f > 9223372036854775807:
        return None
    return int(f)
try:
    f = open(p, "rb")
except FileNotFoundError:
    print('{"missing":true}')
    sys.exit(0)
cost = None
context_tokens = None
model = None
provider = None
tps = None
offset = 0
with f:
    length = os.fstat(f.fileno()).st_size
    for raw in f:
        if not raw.endswith(b"\n"):
            break
        offset += len(raw)
        if b"usage" not in raw:
            continue
        try:
            entry = json.loads(raw)
        except Exception:
            continue
        if not isinstance(entry, dict):
            continue
        kind = entry.get("type")
        msg = entry.get("message") if isinstance(entry.get("message"), dict) else None
        usage = None
        if kind == "model_usage":
            u = entry.get("usage")
            usage = u if isinstance(u, dict) else None
        elif kind == "message" and msg and msg.get("role") == "assistant":
            u = msg.get("usage")
            usage = u if isinstance(u, dict) else None
            if usage:
                stop = msg.get("stopReason")
                if stop not in ("aborted", "error"):
                    m = msg.get("model")
                    if isinstance(m, str) and m:
                        model = m
                        pr = msg.get("provider")
                        provider = pr if isinstance(pr, str) else None
                    snap = msg.get("contextSnapshot")
                    measured = None
                    if isinstance(snap, dict) and to_int(snap.get("promptTokens")) is not None:
                        prompt = to_int(snap.get("promptTokens"))
                        removed = to_int(snap.get("historyRewriteTokensRemoved")) or 0
                        measured = max(0, prompt - removed)
                    elif to_int(usage.get("contextTokens")) is not None:
                        measured = to_int(usage.get("contextTokens"))
                    else:
                        cs = [to_int(usage.get(k)) for k in ("input", "cacheRead", "cacheWrite")]
                        cs = [c for c in cs if c is not None]
                        if cs:
                            measured = sum(cs)
                    if measured is not None:
                        context_tokens = measured
            if usage is not None:
                out = num(usage.get("output"))
                ts = num(msg.get("timestamp"))
                if out is not None and ts is not None:
                    dur = num(msg.get("duration"))
                    if out > 0 and dur is not None and dur >= 100.0:
                        r = out * 1000.0 / dur
                        tps = r if (math.isfinite(r) and r > 0) else None
                    else:
                        tps = None
        elif kind == "message" and msg and msg.get("role") == "toolResult" and msg.get("toolName") == "task":
            d = msg.get("details")
            u = d.get("usage") if isinstance(d, dict) else None
            usage = u if isinstance(u, dict) else None
        if isinstance(usage, dict):
            c = usage.get("cost")
            t = num(c.get("total")) if isinstance(c, dict) else None
            if t is not None:
                s = (cost or 0.0) + t
                if math.isfinite(s):
                    cost = s
print(json.dumps({
    "missing": False,
    "length": max(length, offset),
    "offset": offset,
    "cost": cost,
    "contextTokens": context_tokens,
    "model": model,
    "provider": provider,
    "tokensPerSecond": tps,
}, separators=(",", ":")))
"""#

    static func command(path: String) -> String? {
        guard !path.isEmpty, !path.utf8.contains(0) else { return nil }
        let quotedScript = GitProbe.singleQuoted(pythonScript)
        let quotedPath = GitProbe.singleQuoted(path)
        return "\(HerdrHostPath.pathExport); python3 -c \(quotedScript) \(quotedPath)"
    }

    static func summary(in output: Data) -> AgentSessionUsageSummary? {
        guard
            let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any]
        else { return nil }
        if object["missing"] as? Bool == true {
            return AgentSessionUsageSummary(
                usage: AgentSessionUsage(),
                nextOffset: 0,
                fileLength: 0,
                fileIsMissing: true)
        }
        guard
            let offsetNum = uint64(object["offset"]),
            let lengthNum = uint64(object["length"]),
            offsetNum <= lengthNum
        else { return nil }
        let cost = finiteDouble(object["cost"])
        let contextTokens = intValue(object["contextTokens"])
        let model = (object["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let provider = object["provider"] as? String
        let tps = finiteDouble(object["tokensPerSecond"]).flatMap { $0 > 0 ? $0 : nil }
        return AgentSessionUsageSummary(
            usage: AgentSessionUsage(
                cost: cost,
                contextTokens: contextTokens,
                model: model,
                provider: provider,
                tokensPerSecond: tps),
            nextOffset: offsetNum,
            fileLength: lengthNum,
            fileIsMissing: false)
    }

    private static func finiteDouble(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber else { return nil }
        let d = number.doubleValue
        return d.isFinite ? d : nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        guard let d = finiteDouble(value), d >= Double(Int.min), d <= Double(Int.max) else {
            return nil
        }
        return Int(d)
    }

    private static func uint64(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber else { return nil }
        let d = number.doubleValue
        guard d.isFinite, d >= 0, d <= Double(UInt64.max) else { return nil }
        return number.uint64Value
    }
}
