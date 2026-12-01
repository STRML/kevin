// `apns.json`, beside the registrations: the owner's APNs signing key and the
// app's topic (ADR 0069). It and the key file it names must be readable by their
// owner alone.

import { createHash, createPrivateKey } from "node:crypto";
import { closeSync, fstatSync, openSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";

const CONFIG_FILE = "apns.json";
const GROUP_AND_WORLD = 0o077;
const REQUIRED = ["key_path", "key_id", "team_id", "topic"];
const LOOPBACK_ORIGIN = /^http:\/\/(?:127\.0\.0\.1|\[::1\]):\d{1,5}$/;

export const APNS_ORIGINS = Object.freeze({
  production: "https://api.push.apple.com",
  sandbox: "https://api.sandbox.push.apple.com",
});

class Problem extends Error {}

function readOwnerOnly(path, what) {
  let descriptor;
  try {
    descriptor = openSync(path, "r");
  } catch (error) {
    if (error.code === "ENOENT") throw new Problem(`no ${what} at ${path}`);
    throw new Problem(`cannot read ${path}: ${error.code}`);
  }
  try {
    const mode = fstatSync(descriptor).mode & 0o777;
    if ((mode & GROUP_AND_WORLD) !== 0) {
      throw new Problem(`${path} is mode ${mode.toString(8)}, open to other users; run chmod 600 on it`);
    }
    return readFileSync(descriptor, "utf8");
  } finally {
    closeSync(descriptor);
  }
}

/** An `origins` override stands in for APNs on this machine only, never elsewhere. */
function originsFrom(value) {
  if (value === undefined) return APNS_ORIGINS;
  const origins = { production: value?.production, sandbox: value?.sandbox };
  if (!Object.values(origins).every((origin) => LOOPBACK_ORIGIN.test(origin))) {
    throw new Problem(`${CONFIG_FILE} origins may name only http://127.0.0.1 or http://[::1] ports`);
  }
  return origins;
}

function signingKey(pem, path) {
  let key;
  try {
    key = createPrivateKey(pem);
  } catch {
    key = null;
  }
  if (key?.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
    throw new Problem(`${path} holds no P-256 private key (the .p8 file Apple issues)`);
  }
  return key;
}

function keyFilePath(directory, value) {
  if (value.startsWith("~/")) return join(homedir(), value.slice(2));
  return resolve(directory, value);
}

function load(directory) {
  const path = join(directory, CONFIG_FILE);
  const text = readOwnerOnly(path, CONFIG_FILE);
  let file;
  try {
    file = JSON.parse(text);
  } catch {
    throw new Problem(`${path} is not JSON`);
  }
  const missing = REQUIRED.filter((field) => typeof file?.[field] !== "string" || file[field] === "");
  if (missing.length > 0) throw new Problem(`${path} is missing ${missing.join(", ")}`);
  const origins = originsFrom(file.origins);
  const keyPath = keyFilePath(directory, file.key_path);
  const pem = readOwnerOnly(keyPath, "APNs key file");
  return {
    keyId: file.key_id,
    teamId: file.team_id,
    topic: file.topic,
    origins,
    key: signingKey(pem, keyPath),
    fingerprint: createHash("sha256").update(text).update(pem).digest("hex"),
  };
}

/** `{config}`, or `{problem}` saying why nothing can be sent. Read afresh each time. */
export function readApnsConfig(directory) {
  try {
    return { config: load(directory) };
  } catch (error) {
    if (!(error instanceof Problem)) throw error;
    return { problem: error.message };
  }
}
