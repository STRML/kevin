// `apns.json`, beside the registrations: the owner's APNs signing key and the
// app's topic (ADR 0069). It and the key file it names must be readable by their
// owner alone.

import { createHash, createPrivateKey } from "node:crypto";
import { closeSync, constants, fstatSync, openSync, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";

const CONFIG_FILE = "apns.json";
const GROUP_AND_WORLD = 0o077;
const REQUIRED = ["key_path", "key_id", "team_id", "topic"];
// Each of these goes into a request header or the signed token as written.
const FIELD_SHAPES = { key_id: /^[A-Za-z0-9]+$/, team_id: /^[A-Za-z0-9]+$/, topic: /^[A-Za-z0-9.-]+$/ };
const LOOPBACK_ORIGIN = /^http:\/\/(?:127\.0\.0\.1|\[::1\]):(\d{1,5})$/;
const HIGHEST_PORT = 65_535;

export const APNS_ORIGINS = Object.freeze({
  production: "https://api.push.apple.com",
  sandbox: "https://api.sandbox.push.apple.com",
});

class Problem extends Error {
  /** `state` is "missing" for no apns.json, else "unreadable". */
  constructor(message, state = "unreadable") {
    super(message);
    this.state = state;
  }
}

function readOwnerOnly(path, what, absence = "unreadable") {
  let descriptor;
  try {
    // A named pipe would otherwise hold the Helper until something wrote to it.
    descriptor = openSync(path, constants.O_RDONLY | constants.O_NONBLOCK);
  } catch (error) {
    if (error.code === "ENOENT") throw new Problem(`no ${what} at ${path}`, absence);
    throw new Problem(`cannot read ${path}: ${error.code}`);
  }
  try {
    const stats = fstatSync(descriptor);
    if (!stats.isFile()) throw new Problem(`the ${what} at ${path} is not a file`);
    const mode = stats.mode & 0o777;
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
  const isLoopback = (origin) => {
    if (typeof origin !== "string") return false;
    const port = Number(LOOPBACK_ORIGIN.exec(origin)?.[1]);
    return port >= 1 && port <= HIGHEST_PORT;
  };
  if (!Object.values(origins).every(isLoopback)) {
    throw new Problem(`${CONFIG_FILE} origins may name only http://127.0.0.1 or http://[::1] ports`);
  }
  return origins;
}

let lastParsed = { pem: null, key: null };

function signingKey(pem, path) {
  if (pem === lastParsed.pem) return lastParsed.key;
  let key;
  try {
    key = createPrivateKey(pem);
  } catch {
    key = null;
  }
  if (key?.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
    throw new Problem(`${path} holds no P-256 private key (the .p8 file Apple issues)`);
  }
  lastParsed = { pem, key };
  return key;
}

function keyFilePath(directory, value) {
  if (value.startsWith("~/")) return join(homedir(), value.slice(2));
  return resolve(directory, value);
}

function digest(...parts) {
  const hash = createHash("sha256");
  for (const part of parts) hash.update(part);
  return hash.digest("hex");
}

function load(directory) {
  const path = join(directory, CONFIG_FILE);
  const text = readOwnerOnly(path, CONFIG_FILE, "missing");
  let file;
  try {
    file = JSON.parse(text);
  } catch {
    throw new Problem(`${path} is not JSON`);
  }
  const missing = REQUIRED.filter((field) => typeof file?.[field] !== "string" || file[field] === "");
  if (missing.length > 0) throw new Problem(`${path} is missing ${missing.join(", ")}`);
  const malformed = Object.keys(FIELD_SHAPES).filter((field) => !FIELD_SHAPES[field].test(file[field]));
  if (malformed.length > 0) throw new Problem(`${path} has a malformed ${malformed.join(", ")}`);
  const origins = originsFrom(file.origins);
  const keyPath = keyFilePath(directory, file.key_path);
  const pem = readOwnerOnly(keyPath, "APNs key file");
  return {
    keyId: file.key_id,
    teamId: file.team_id,
    topic: file.topic,
    origins,
    key: signingKey(pem, keyPath),
    signer: digest(file.team_id, "\0", file.key_id, "\0", pem),
    fingerprint: digest(text, pem),
  };
}

/**
 * `{config}`, or `{problem, state}` saying why nothing can be sent: `state` is
 * "missing" when there is no apns.json, else "unreadable".
 * Read afresh each time. Never throws: the Helper does more than push, and
 * must keep running.
 */
export function readApnsConfig(directory) {
  try {
    return { config: load(directory) };
  } catch (error) {
    if (error instanceof Problem) return { problem: error.message, state: error.state };
    return { problem: `cannot read ${CONFIG_FILE} or its key: ${error.code ?? error.name}`, state: "unreadable" };
  }
}
