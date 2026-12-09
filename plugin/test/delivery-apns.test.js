// Direct APNs delivery (ADR 0069), against a fake HTTP/2 APNs on loopback.

import { afterEach, beforeEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { constants } from "node:http2";
import { Socket, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { decryptActivityEnvelope } from "../src/activity-envelope.js";
import { apnsSender, createApnsSender } from "../src/delivery/apns.js";
import { APNS_ORIGINS, readApnsConfig } from "../src/delivery/apns-config.js";
import { KEY_ID, TEAM_ID, TOPIC, providerClaims, startFakeApns, writeApnsConfig } from "./support/fake-apns.js";

const KEY = Buffer.from(Array.from({ length: 32 }, (_, i) => i));
const TOKEN = "a1".repeat(32);
const OTHER = "b2".repeat(32);
const DEVICE = { token: TOKEN, env: "sandbox", key: KEY };
const OTHER_DEVICE = { token: OTHER, env: "sandbox", key: KEY };
const MINUTE = 60_000;

let directory;
let fake;
let logs;
let senders;

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), "apns-"));
  logs = [];
  senders = [];
  writeFileSync(join(directory, "notify.json"), JSON.stringify({ retry_delay_ms: 1 }));
});

afterEach(async () => {
  for (const sender of senders) sender.close();
  await fake?.close();
  fake = undefined;
  rmSync(directory, { recursive: true, force: true });
});

function sender(options = {}) {
  const made = createApnsSender({ directory, log: (line) => logs.push(line), ...options });
  senders.push(made);
  return made;
}

function clock(start = 1_800_000_000_000) {
  const time = { now: start };
  time.read = () => time.now;
  return time;
}

async function configured(respond, options) {
  fake = await startFakeApns(respond);
  const key = writeApnsConfig(directory, fake);
  return { key, apns: sender(options) };
}

const answering = (status, reason, headers) => () => ({ status, body: reason ? { reason } : undefined, headers });
const failsWith = (code) => (error) => error.name === "ApnsError" && error.code === code;

suite("apns.json", () => {
  test("absent with relay disabled: sends nothing and says so once", async () => {
    fake = await startFakeApns();
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ relay_url: "" }));
    const apns = sender();

    assert.equal(apns.ready(), false);
    assert.equal(apns.ready(), false);
    await assert.rejects(apns.sendAlert(DEVICE, "ENVELOPE", "COLLAPSE"), failsWith("unconfigured"));

    assert.equal(logs.length, 1);
    assert.match(logs[0], /no apns\.json/);
    assert.equal(fake.requests.length, 0);
  });

  for (const [name, options] of [
    ["a group-readable apns.json", { mode: 0o640 }],
    ["a world-readable apns.json", { mode: 0o604 }],
    ["a group-readable key file", { keyMode: 0o640 }],
    ["a world-readable key file", { keyMode: 0o644 }],
  ]) {
    test(`${name} is refused`, async () => {
      fake = await startFakeApns();
      writeApnsConfig(directory, fake, options);
      const apns = sender();

      await assert.rejects(apns.sendAlert(DEVICE, "ENVELOPE", "COLLAPSE"), failsWith("unconfigured"));

      assert.match(logs.join("\n"), /chmod 600/);
      assert.equal(fake.requests.length, 0);
    });
  }

  test("a repaired file is picked up without a restart", async () => {
    fake = await startFakeApns();
    const { configPath } = writeApnsConfig(directory, fake, { mode: 0o644 });
    const apns = sender();
    assert.equal(apns.ready(), false);

    chmodSync(configPath, 0o600);

    assert.equal(await apns.sendAlert(DEVICE, "ENVELOPE", "COLLAPSE"), "ok");
  });

  for (const field of ["key_path", "key_id", "team_id", "topic"]) {
    test(`without ${field} it is refused`, () => {
      writeApnsConfig(directory, undefined, { fields: { [field]: "" } });
      assert.match(readApnsConfig(directory).problem, new RegExp(field));
    });
  }

  for (const field of ["key_path", "apns.json"]) {
    test(`a directory as ${field} is a problem to report, never a crash`, async () => {
      fake = await startFakeApns();
      if (field === "key_path") writeApnsConfig(directory, fake, { fields: { key_path: "." } });
      else mkdirSync(join(directory, "apns.json"), { mode: 0o700 });
      chmodSync(directory, 0o700);
      const apns = sender();

      assert.equal(apns.ready(), false);
      assert.match(logs.join("\n"), /not a file/);
    });

    test(`a named pipe as ${field} is refused without waiting for a writer`, () => {
      if (field === "key_path") {
        execFileSync("mkfifo", ["-m", "600", join(directory, "pipe")]);
        writeApnsConfig(directory, undefined, { fields: { key_path: "pipe" } });
      } else {
        execFileSync("mkfifo", ["-m", "600", join(directory, "apns.json")]);
      }
      const module = new URL("../src/delivery/apns-config.js", import.meta.url).href;
      const script = `import { readApnsConfig } from ${JSON.stringify(module)};
        process.stdout.write(readApnsConfig(${JSON.stringify(directory)}).problem);`;

      const said = execFileSync(process.execPath, ["--input-type=module", "-e", script], { encoding: "utf8", timeout: 5000 });

      assert.match(said, /not a file/);
    });
  }

  for (const [field, value] of [
    ["topic", "com.example.app\n"],
    ["topic", "com example"],
    ["key_id", "KEY ID"],
    ["team_id", "TEAM\tID"],
  ]) {
    test(`a ${field} of ${JSON.stringify(value)} is refused`, () => {
      writeApnsConfig(directory, undefined, { fields: { [field]: value } });
      assert.match(readApnsConfig(directory).problem, new RegExp(field));
    });
  }

  for (const port of [0, 65536, 99999]) {
    test(`an origin on port ${port} is refused`, () => {
      const origin = `http://127.0.0.1:${port}`;
      writeApnsConfig(directory, undefined, { fields: { origins: { production: origin, sandbox: origin } } });
      assert.match(readApnsConfig(directory).problem, /origins/);
    });
  }

  test("one sender serves a folder however it is spelled, and takes a real log when given one", () => {
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ relay_url: "" }));
    const quiet = apnsSender({ directory });
    const heard = [];

    const loud = apnsSender({ directory: `${directory}/`, log: (line) => heard.push(line) });
    loud.ready();

    assert.equal(loud, quiet);
    assert.match(heard.join("\n"), /no apns\.json/);
  });

  test("a key that is no P-256 private key is refused", () => {
    const { keyPath } = writeApnsConfig(directory, undefined);
    writeFileSync(keyPath, "not a key");
    assert.match(readApnsConfig(directory).problem, /P-256/);
  });

  test("a key path may be relative to the folder of apns.json", () => {
    writeApnsConfig(directory, undefined, { fields: { key_path: "AuthKey_TEST.p8" } });
    assert.equal(readApnsConfig(directory).problem, undefined);
  });

  test("goes to Apple when no origin is named", () => {
    writeApnsConfig(directory, undefined);
    assert.deepEqual(readApnsConfig(directory).config.origins, APNS_ORIGINS);
    assert.deepEqual(APNS_ORIGINS, {
      production: "https://api.push.apple.com",
      sandbox: "https://api.sandbox.push.apple.com",
    });
  });

  test("an origin that is a list rather than text is refused", () => {
    const origin = ["http://127.0.0.1:8080"];
    writeApnsConfig(directory, undefined, { fields: { origins: { production: origin, sandbox: origin } } });
    assert.match(readApnsConfig(directory).problem, /origins/);
  });

  for (const origin of ["https://heeler-apns.bybee.dev", "http://10.0.0.5:80", "https://api.push.apple.com.evil.test"]) {
    test(`an origin off this machine is refused: ${origin}`, () => {
      writeApnsConfig(directory, undefined, { fields: { origins: { production: origin, sandbox: origin } } });
      assert.match(readApnsConfig(directory).problem, /origins/);
    });
  }
});

suite("an alert", () => {
  test("goes to the token's environment with the alert headers and body", async () => {
    const { key, apns } = await configured(undefined, { now: clock().read });

    assert.equal(await apns.sendAlert(DEVICE, "ENVELOPE", "COLLAPSE"), "ok");
    assert.equal(await apns.sendAlert({ ...OTHER_DEVICE, env: "production" }, "ENVELOPE", "COLLAPSE"), "ok");

    const [sandbox, production] = fake.requests;
    assert.deepEqual([sandbox.env, production.env], ["sandbox", "production"]);
    assert.equal(sandbox.path, `/3/device/${TOKEN}`);
    assert.equal(sandbox.headers[":method"], "POST");
    assert.equal(sandbox.headers["apns-topic"], TOPIC);
    assert.equal(sandbox.headers["apns-push-type"], "alert");
    assert.equal(sandbox.headers["apns-priority"], "10");
    assert.equal(sandbox.headers["apns-collapse-id"], "COLLAPSE");
    assert.deepEqual(sandbox.payload, {
      aps: { alert: { title: "Kevin", body: "Agent update" }, sound: "default", "mutable-content": 1 },
      envelope: "ENVELOPE",
    });
    const claims = providerClaims(sandbox, key.publicKey);
    assert.deepEqual(
      { alg: claims.alg, kid: claims.kid, iss: claims.iss, iat: claims.iat },
      { alg: "ES256", kid: KEY_ID, iss: TEAM_ID, iat: 1_800_000_000 },
    );
  });

  test("reuses one connection", async () => {
    const { apns } = await configured();
    await apns.sendAlert(DEVICE, "ENVELOPE", "COLLAPSE");
    await apns.sendAlert(OTHER_DEVICE, "ENVELOPE", "COLLAPSE");
    assert.equal(fake.sessionCount(), 1);
  });

  test("a token that is not hex is never put in a request", async () => {
    const { apns } = await configured();
    await assert.rejects(apns.sendAlert({ ...DEVICE, token: "../3/device/x" }, "E", "C"), failsWith("bad_token"));
    assert.equal(fake.requests.length, 0);
  });

  for (const env of [undefined, "development"]) {
    test(`a device whose environment is ${env} is never put in a request`, async () => {
      const { apns } = await configured();
      await assert.rejects(apns.sendAlert({ ...DEVICE, env }, "E", "C"), failsWith("bad_env"));
      assert.equal(fake.requests.length, 0);
    });
  }

  test("a payload over APNs's 4096 bytes is not sent", async () => {
    const { apns } = await configured();
    await assert.rejects(apns.sendAlert(DEVICE, "E".repeat(4096), "C"), failsWith("too_large"));
    assert.equal(fake.requests.length, 0);
  });
});

suite("the provider token", () => {
  test("is reused for 50 minutes and signed again after", async () => {
    const time = clock();
    const { key, apns } = await configured(undefined, { now: time.read });
    const jwtOf = (index) => providerClaims(fake.requests[index], key.publicKey).jwt;

    await apns.sendAlert(DEVICE, "E", "C");
    time.now += 49 * MINUTE;
    await apns.sendAlert(OTHER_DEVICE, "E", "C");
    time.now += 2 * MINUTE;
    await apns.sendAlert(DEVICE, "E", "C");

    assert.equal(jwtOf(1), jwtOf(0));
    assert.notEqual(jwtOf(2), jwtOf(0));
  });

  test("a replaced key signs again at once", async () => {
    const { apns } = await configured();
    await apns.sendAlert(DEVICE, "E", "C");

    const replaced = writeApnsConfig(directory, fake);
    await apns.sendAlert(DEVICE, "E", "C");

    assert.ok(providerClaims(fake.requests[1], replaced.publicKey));
  });

  test("editing apns.json signs nothing again while the key stays", async () => {
    const { key, apns } = await configured();
    await apns.sendAlert(DEVICE, "E", "C");
    const path = join(directory, "apns.json");
    for (const topic of ["com.example.one", "com.example.two"]) {
      writeFileSync(path, JSON.stringify({ ...JSON.parse(readFileSync(path, "utf8")), topic }));
      await apns.sendAlert(DEVICE, "E", "C");
    }

    const jwts = fake.requests.map((request) => providerClaims(request, key.publicKey).jwt);
    assert.equal(new Set(jwts).size, 1);
    assert.equal(fake.requests.at(-1).headers["apns-topic"], "com.example.two");
  });

  test("an expired one older than 20 minutes is signed again, once", async () => {
    const time = clock();
    let expired = false;
    const { key, apns } = await configured(
      () => (expired ? ((expired = false), { status: 403, body: { reason: "ExpiredProviderToken" } }) : { status: 200 }),
      { now: time.read },
    );
    await apns.sendAlert(DEVICE, "E", "C");
    time.now += 30 * MINUTE;
    expired = true;

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

    const [first, refused, resent] = fake.requests.map((request) => providerClaims(request, key.publicKey).jwt);
    assert.equal(refused, first);
    assert.notEqual(resent, first);
  });

  test("an expired one younger than 20 minutes is not signed again", async () => {
    const { apns } = await configured(answering(403, "ExpiredProviderToken"));
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("rejected"));
    assert.equal(fake.requests.length, 1);
  });
});

// Failure matrix row 13: APNs rejects a token; drop the registration; never retry in a storm.
suite("a token APNs rejects", () => {
  for (const [status, reason] of [
    [410, "Unregistered"],
    [410, "ExpiredToken"],
  ]) {
    test(`${status} ${reason} reads as pruned after one request`, async () => {
      const { apns } = await configured(answering(status, reason));
      assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "pruned");
      assert.equal(fake.requests.length, 1);
    });
  }

  test("sends already waiting for that token make no request of their own", async () => {
    const { apns } = await configured(answering(410, "Unregistered"));

    const outcomes = await Promise.all(Array.from({ length: 20 }, () => apns.sendAlert(DEVICE, "E", "C")));

    assert.deepEqual([...new Set(outcomes)], ["pruned"]);
    assert.equal(fake.requests.length, 1);
  });

  test("a token registered again afterwards is tried again", async () => {
    let gone = true;
    const { apns } = await configured(() => ({ status: gone ? 410 : 200 }));
    await apns.sendAlert(DEVICE, "E", "C");
    gone = false;
    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
  });

  for (const [status, reason] of [
    [400, "DeviceTokenNotForTopic"],
    [400, "TopicDisallowed"],
    [403, "InvalidProviderToken"],
    [405, "MethodNotAllowed"],
  ]) {
    test(`${status} ${reason} is a fault to fix, so it throws once and prunes nothing`, async () => {
      const { apns } = await configured(answering(status, reason));
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), new RegExp(`${status} ${reason}`));
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("backing_off"));
      assert.equal(fake.requests.length, 1);
    });
  }

  test("a refused provider token holds back every device", async () => {
    const { apns } = await configured(answering(403, "InvalidProviderToken"));
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    await assert.rejects(apns.sendAlert(OTHER_DEVICE, "E", "C"), failsWith("backing_off"));
    assert.equal(fake.requests.length, 1);
  });

  test("a refused provider token leaves the other environment alone", async () => {
    // A key may be issued for one environment only.
    const { apns } = await configured((request) => ({ status: request.env === "sandbox" ? 403 : 200 }));
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    assert.equal(await apns.sendAlert({ ...OTHER_DEVICE, env: "production" }, "E", "C"), "ok");
  });

  test("a fixed key or topic is tried at once", async () => {
    let status = 403;
    const { apns } = await configured(() => ({ status }));
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    status = 200;

    writeApnsConfig(directory, fake);

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
  });
});

// Xcode builds hold sandbox tokens and TestFlight builds production ones, and
// APNs answers BadDeviceToken to either at the wrong origin.
suite("400 BadDeviceToken", () => {
  const BAD = { status: 400, body: { reason: "BadDeviceToken" } };
  const accepting = (environment) => (request) => (request.env === environment ? { status: 200 } : BAD);
  const environments = () => fake.requests.map((request) => request.env);
  const ACTIVITY = "c0".repeat(32);

  function register(fields) {
    const entry = { token: TOKEN, key: KEY.toString("base64url"), env: "sandbox", notify: { blocked: true }, ...fields };
    writeFileSync(join(directory, "notifications.json"), JSON.stringify({ v: 1, devices: [entry] }));
  }

  const registered = () => JSON.parse(readFileSync(join(directory, "notifications.json"), "utf8")).devices;

  for (const [from, to] of [["sandbox", "production"], ["production", "sandbox"]]) {
    test(`a token registered as ${from} that is ${to} is delivered and stored as ${to}`, async () => {
      register({ env: from, extra: "kept" });
      const { apns } = await configured(accepting(to));

      assert.equal(await apns.sendAlert({ ...DEVICE, env: from }, "E", "C"), "ok");

      assert.deepEqual(environments(), [from, to]);
      assert.deepEqual(registered(), [{ ...registered()[0], env: to, extra: "kept" }]);
      assert.equal(fake.requests[1].path, `/3/device/${TOKEN}`);
    });

    test(`the next send from ${from} to ${to} then takes one request`, async () => {
      register({ env: from });
      const { apns } = await configured(accepting(to));
      await apns.sendAlert({ ...DEVICE, env: from }, "E", "C");

      assert.equal(await apns.sendAlert({ ...DEVICE, env: registered()[0].env }, "E", "C"), "ok");

      assert.deepEqual(environments(), [from, to, to]);
    });

    test(`refused by both, starting at ${from}, reads as pruned after one try each`, async () => {
      register({ env: from });
      const { apns } = await configured(() => BAD);

      assert.equal(await apns.sendAlert({ ...DEVICE, env: from }, "E", "C"), "pruned");

      assert.deepEqual(environments(), [from, to]);
      assert.equal(registered()[0].env, from);
    });
  }

  test("the other environment saying 410 reads as pruned", async () => {
    const { apns } = await configured((request) => (request.env === "sandbox" ? BAD : { status: 410 }));
    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "pruned");
  });

  test("sends already waiting go straight to the environment that accepted", async () => {
    register();
    const { apns } = await configured(accepting("production"));

    const outcomes = await Promise.all(Array.from({ length: 20 }, () => apns.sendAlert(DEVICE, "E", "C")));

    assert.deepEqual([...new Set(outcomes)], ["ok"]);
    assert.deepEqual(environments(), ["sandbox", ...Array(20).fill("production")]);
  });

  for (const [name, answer] of [
    ["refuses the key", { status: 403, body: { reason: "BadEnvironmentKeyInToken" } }],
    ["fails", { status: 500 }],
    ["is unavailable", { status: 503 }],
  ]) {
    test(`keeps the registration when the other environment ${name}, without a storm`, async () => {
      register();
      const before = registered();
      const { apns } = await configured((request) => (request.env === "sandbox" ? BAD : answer), {
        now: clock().read,
      });

      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("rejected"));
      const sent = fake.requests.length;
      for (let send = 0; send < 5; send += 1) {
        await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("backing_off"));
      }

      assert.equal(fake.requests.length, sent);
      assert.ok(sent <= 4, `${sent} requests`);
      assert.deepEqual(registered(), before);
    });
  }

  test("a Live Activity token is corrected where it is, leaving the alert token's environment", async () => {
    register({ live_activity: { token: ACTIVITY, extra: "kept" } });
    const { apns } = await configured(accepting("production"));

    assert.equal(await apns.sendActivity({ ...DEVICE, token: ACTIVITY }, content([agent()]), REQUEST), "ok");

    assert.equal(registered()[0].env, "sandbox");
    assert.deepEqual(registered()[0].live_activity, { token: ACTIVITY, extra: "kept", env: "production" });
  });

  test("delivers even when the registration cannot be rewritten, and says so", async () => {
    const { apns } = await configured(accepting("production"));
    mkdirSync(join(directory, "notifications.json.tmp-" + process.pid));
    register();

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

    assert.match(logs.join("\n"), /could not store/);
    assert.equal(logs.join("\n").includes(TOKEN.slice(0, 8)), false);
  });
});

suite("429 and 5xx", () => {
  for (const status of [429, 500, 503]) {
    test(`${status} is tried three times and no more, however many sends wait`, async () => {
      const { apns } = await configured(answering(status, "Busy"), { now: clock().read });

      const results = await Promise.allSettled(Array.from({ length: 22 }, () => apns.sendAlert(DEVICE, "E", "C")));

      assert.ok(results.every((result) => result.status === "rejected"));
      assert.equal(fake.requests.length, 3);
    });
  }

  test("succeeds when a later try does", async () => {
    const { apns } = await configured((_request, index) => ({ status: index === 0 ? 503 : 200 }));
    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
    assert.equal(fake.requests.length, 2);
  });

  test("waits longer between tries each time", async () => {
    const waits = [];
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ retry_delay_ms: 1000 }));
    const { apns } = await configured(answering(500), { sleep: async (ms) => waits.push(ms) });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    assert.deepEqual(waits, [1000, 2000]);
  });

  test("the pause after each failed send grows to a 15 minute ceiling", async () => {
    const time = clock();
    writeFileSync(join(directory, "notify.json"), JSON.stringify({ retry_delay_ms: 1000 }));
    const { apns } = await configured(answering(500), { now: time.read, sleep: async () => {} });

    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("rejected"));
    for (const seconds of [8, 16, 32, 64, 128, 256, 512, 900, 900]) {
      time.now += seconds * 1000 - 1;
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("backing_off"), `${seconds} s`);
      time.now += 1;
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("rejected"), `${seconds} s`);
    }
    assert.equal(fake.requests.length, 30);
  });

  test("a success ends the pause", async () => {
    const time = clock();
    let status = 500;
    const { apns } = await configured(() => ({ status }), { now: time.read });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    time.now += MINUTE;
    status = 200;
    await apns.sendAlert(DEVICE, "E", "C");
    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
  });

  test("honors Retry-After", async () => {
    const time = clock();
    const { apns } = await configured(answering(429, "TooManyRequests", { "retry-after": "120" }), { now: time.read });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    const sent = fake.requests.length;

    time.now += 119_000;
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("backing_off"));

    assert.equal(sent, 1);
    assert.equal(fake.requests.length, 1);
  });

  for (const status of [500, 502, 503, 504]) {
    test(`a ${status} holds back every device of that environment`, async () => {
      const { apns } = await configured((request) => ({ status: request.env === "sandbox" ? status : 200 }), {
        now: clock().read,
      });
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
      await assert.rejects(apns.sendAlert(OTHER_DEVICE, "E", "C"), failsWith("backing_off"));
      assert.equal(await apns.sendAlert({ ...OTHER_DEVICE, env: "production" }, "E", "C"), "ok");
    });
  }

  test("a Retry-After written as a date is honored", async () => {
    const time = clock();
    const date = new Date(time.now + 120_000).toUTCString();
    const { apns } = await configured(answering(503, "ServiceUnavailable", { "retry-after": date }), { now: time.read });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));

    time.now += 119_000;
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("backing_off"));

    assert.equal(fake.requests.length, 1);
  });

  for (const value of ["0", "Thu, 01 Jan 1970 00:00:00 GMT"]) {
    test(`any Retry-After, ${value} too, ends the tries of that send`, async () => {
      const { apns } = await configured(answering(429, "TooManyRequests", { "retry-after": value }));
      await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
      assert.equal(fake.requests.length, 1);
    });
  }

  test("a success that was already on its way ends no pause set meanwhile", async () => {
    let release;
    const held = new Promise((done) => (release = done));
    let arrived;
    const first = new Promise((done) => (arrived = done));
    const { apns } = await configured(async (request) => {
      if (request.body.token !== TOKEN) return { status: 503, headers: { "retry-after": "300" } };
      arrived();
      await held;
      return { status: 200 };
    }, { now: clock().read });
    const slow = apns.sendAlert(DEVICE, "E", "C");
    await first;
    await assert.rejects(apns.sendAlert(OTHER_DEVICE, "E", "C"));
    release();
    assert.equal(await slow, "ok");

    await assert.rejects(apns.sendAlert({ ...OTHER_DEVICE, token: "d4".repeat(32) }, "E", "C"), failsWith("backing_off"));
  });

  test("one device's failure holds back no other", async () => {
    const { apns } = await configured((request) => ({ status: request.body.token === TOKEN ? 429 : 200 }), {
      now: clock().read,
    });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"));
    assert.equal(await apns.sendAlert(OTHER_DEVICE, "E", "C"), "ok");
  });
});

suite("an APNs that cannot be reached", () => {
  async function closedOrigin() {
    const server = createServer();
    await new Promise((done) => server.listen(0, "127.0.0.1", done));
    const { port } = server.address();
    await new Promise((done) => server.close(done));
    return `http://127.0.0.1:${port}`;
  }

  test("fails, pauses the environment, and crashes nothing", async () => {
    const origin = await closedOrigin();
    writeApnsConfig(directory, { origins: { production: origin, sandbox: origin } });
    const apns = sender({ now: clock().read });

    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("unreachable"));
    await assert.rejects(apns.sendAlert(OTHER_DEVICE, "E", "C"), failsWith("backing_off"));
  });

  test("a request that is never answered times out", async () => {
    const { apns } = await configured(() => ({ hang: true }), { requestTimeoutMs: 50, now: clock().read });
    await assert.rejects(apns.sendAlert(DEVICE, "E", "C"), failsWith("unreachable"));
    assert.equal(fake.requests.length, 3);
  });

  test("a dropped connection is replaced", async () => {
    const { apns } = await configured();
    await apns.sendAlert(DEVICE, "E", "C");
    fake.dropConnections();
    await new Promise((done) => setTimeout(done, 20));

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
    assert.equal(fake.sessionCount(), 1);
  });
});

suite("a connection that breaks under a push", () => {
  const ACTIVITY = { ...DEVICE, token: "c0".repeat(32) };
  const sentTo = (token) => fake.requests.filter((request) => request.body.token === token).length;
  const later = (ms) => new Promise((done) => setTimeout(done, ms));

  test("an accepted push whose body is cut off is delivered, not sent again", async () => {
    const { apns } = await configured(() => ({ status: 200, body: { note: "accepted" }, cutOff: true }));
    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
    assert.equal(fake.requests.length, 1);
  });

  for (const [status, reason] of [
    [400, "BadDeviceToken"],
    [403, "ExpiredProviderToken"],
  ]) {
    test(`a ${status} whose reason is cut off is tried again rather than guessed at`, async () => {
      const { apns } = await configured((_request, index) =>
        index === 0 ? { status, body: { reason }, cutOff: true } : { status: 200 }, { now: clock().read });

      assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

      assert.deepEqual(fake.requests.map((request) => request.env), ["sandbox", "sandbox"]);
      assert.equal(await apns.sendAlert(OTHER_DEVICE, "E", "C"), "ok");
    });
  }

  // Node closes the connection gracefully on code 0 and destroys it on any other.
  for (const code of [0, 2]) test(`a GOAWAY with code ${code} sends the push APNs accepted once, and repeats only the refused one`, async () => {
    let accepted;
    let seen = 0;
    let arrived;
    const first = new Promise((done) => (arrived = done));
    const { apns } = await configured(async (request) => {
      seen += 1;
      if (seen === 1) {
        accepted = request.streamId;
        arrived();
        await later(80);
        return { status: 200 };
      }
      if (seen === 2) {
        request.session.goaway(code, accepted);
        return { hang: true };
      }
      return { status: 200 };
    });
    const alert = apns.sendAlert(DEVICE, "E", "C");
    await first;

    const activity = apns.sendActivity(ACTIVITY, content([]), REQUEST);

    assert.deepEqual(await Promise.all([alert, activity]), ["ok", "ok"]);
    await later(100);
    assert.equal(sentTo(DEVICE.token), 1);
    assert.equal(sentTo(ACTIVITY.token), 2);
  });

  for (const [name, end] of [
    ["the connection then drops", (session) => setTimeout(() => session.destroy(), 20)],
    ["no answer then comes", () => {}],
  ]) {
    test(`a push inside a GOAWAY's range is never sent twice when ${name}`, async () => {
      const { apns } = await configured((request) => {
        request.session.goaway(0, request.streamId);
        end(request.session);
        return { hang: true };
      }, { requestTimeoutMs: 80 });

      assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

      assert.equal(fake.requests.length, 1);
      assert.match(logs.join("\n"), /not sending it again/);
      assert.equal(logs.join("\n").includes(TOKEN.slice(0, 8)), false);
    });
  }

  const DROPPED = (session) => setTimeout(() => session.destroy(), 20);
  const LARGEST_STREAM = 2 ** 31 - 1;

  // A server closing gracefully first names no stream at all, then the real one.
  test("a push open under a GOAWAY that names no last stream yet is tried again", async () => {
    const { apns } = await configured((request, index) => {
      if (index > 0) return { status: 200 };
      request.session.goaway(0, LARGEST_STREAM);
      // Cut once the sender has heard it, before a second GOAWAY can name a stream.
      request.session.once("goaway", () => fake.dropSockets());
      return { hang: true };
    }, { now: clock().read });

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

    assert.equal(fake.requests.length, 2);
  });

  test("a push APNs resets under a GOAWAY that covers it is tried again", async () => {
    const { apns } = await configured((request, index) => {
      if (index > 0) return { status: 200 };
      request.session.goaway(0, request.streamId);
      setTimeout(() => request.stream.close(constants.NGHTTP2_INTERNAL_ERROR), 20);
      return { hang: true };
    }, { now: clock().read });

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");

    assert.equal(fake.requests.length, 2);
  });

  // A repeat carries the same bytes, so a lost end costs more than a second one.
  test("an unanswered Live Activity push is tried again even inside a GOAWAY's range", async () => {
    const { apns } = await configured((request, index) => {
      if (index > 0) return { status: 200 };
      request.session.goaway(0, request.streamId);
      DROPPED(request.session);
      return { hang: true };
    }, { now: clock().read });

    assert.equal(await apns.sendActivity(ACTIVITY, content([]), { ...REQUEST, event: "end" }), "ok");

    assert.equal(fake.requests.length, 2);
    assert.equal(logs.length, 0, logs.join("\n"));
  });

  /** The sockets the sender opens from here on. */
  function openedSockets(t) {
    const connect = t.mock.method(Socket.prototype, "connect");
    return () => connect.mock.calls.map((call) => call.this);
  }

  for (const code of [0, 2]) {
    test(`an idle connection told to go away with code ${code} is closed`, async (t) => {
      let connection;
      const { apns } = await configured((request) => {
        connection = request.session;
        return { status: 200 };
      });
      const sockets = openedSockets(t);
      await apns.sendAlert(DEVICE, "E", "C");

      connection.goaway(code);
      await later(80);

      assert.equal(sockets().length, 1);
      assert.equal(sockets()[0].destroyed, true);
    });
  }

  test("a connection that was told to go away mid-push closes once that push is answered", async (t) => {
    const { apns } = await configured(async (request) => {
      request.session.goaway(0, request.streamId);
      await later(30);
      return { status: 200 };
    });
    const sockets = openedSockets(t);

    assert.equal(await apns.sendAlert(DEVICE, "E", "C"), "ok");
    await later(80);

    assert.equal(sockets().length, 1);
    assert.equal(sockets()[0].destroyed, true);
  });

  test("one push timing out leaves its neighbor on the same connection to finish", async () => {
    let arrived;
    const hung = new Promise((done) => (arrived = done));
    const { apns } = await configured(async (request) => {
      if (request.body.token === TOKEN) {
        arrived();
        return { hang: true };
      }
      await later(70);
      return { status: 200 };
    }, { requestTimeoutMs: 120, sleep: () => new Promise(() => {}) });
    apns.sendAlert(DEVICE, "E", "C").catch(() => {});
    await hung;
    await later(80);

    assert.equal(await apns.sendAlert(OTHER_DEVICE, "E", "C"), "ok");

    assert.equal(sentTo(OTHER), 1);
  });
});

suite("what a failure says", () => {
  test("names the device by key id, never by any part of its token", async () => {
    const { apns } = await configured(answering(500, "InternalServerError"));
    const error = await apns.sendAlert(DEVICE, "E", "C").catch((caught) => caught);
    assert.match(error.message, /device [A-Za-z0-9_-]{11}/);
    assert.equal(`${error.message}\n${logs.join("\n")}`.includes(TOKEN.slice(0, 8)), false);
  });
});

const content = (agents) => ({ agents, host: "mbp", v: 1 });
const agent = (fields = {}) => ({ kind: "claude", pane: "p1", status: "blocked", title: "Fix", workspace: "app", ...fields });
const REQUEST = { event: "update", priority: 10, timestamp: 1_800_000_000, counts: { working: 0, blocked: 1, done: 0 } };

suite("a Live Activity", () => {
  const opened = (index) => decryptActivityEnvelope(fake.requests[index].body.envelope, KEY);

  test("goes to the live activity topic with sealed details and plaintext counts", async () => {
    const { apns } = await configured();

    assert.equal(await apns.sendActivity(DEVICE, content([agent()]), REQUEST), "ok");

    const [request] = fake.requests;
    assert.equal(request.headers["apns-topic"], `${TOPIC}.push-type.liveactivity`);
    assert.equal(request.headers["apns-push-type"], "liveactivity");
    assert.equal(request.headers["apns-priority"], "10");
    assert.equal(request.headers["apns-collapse-id"], undefined);
    const { "content-state": state, ...aps } = request.payload.aps;
    assert.deepEqual(aps, {
      timestamp: 1_800_000_000,
      event: "update",
      "relevance-score": 3,
      "stale-date": 1_800_000_900,
    });
    assert.deepEqual(Object.keys(state), ["counts", "envelope"]);
    assert.deepEqual(state.counts, REQUEST.counts);
    assert.deepEqual(opened(0), content([agent()]));
    for (const secret of ["Fix", "claude", "mbp"]) assert.equal(request.raw.includes(secret), false, secret);
  });

  for (const [counts, score] of [
    [{ working: 1, blocked: 0, done: 1 }, 2],
    [{ working: 0, blocked: 0, done: 1 }, 1],
    [{ working: 0, blocked: 0, done: 0 }, 0],
  ]) {
    test(`scores ${JSON.stringify(counts)} as ${score}`, async () => {
      const { apns } = await configured();
      await apns.sendActivity(DEVICE, content([]), { ...REQUEST, priority: 5, counts });
      assert.equal(fake.requests[0].payload.aps["relevance-score"], score);
    });
  }

  test("an end dismisses at once and carries no score", async () => {
    const { apns } = await configured();
    await apns.sendActivity(DEVICE, content([]), { ...REQUEST, event: "end", priority: 5 });
    const { aps } = fake.requests[0].payload;
    assert.equal(aps["dismissal-date"], REQUEST.timestamp);
    assert.equal("stale-date" in aps, false);
    assert.equal("relevance-score" in aps, false);
  });

  test("content over the budget sheds titles before it is sent", async () => {
    const { apns } = await configured();
    const agents = Array.from({ length: 5 }, (_, i) => agent({ pane: `p${i}`, title: "t".repeat(600) }));

    await apns.sendActivity(DEVICE, content(agents), REQUEST);

    assert.equal(fake.requests.length, 1);
    assert.ok(Buffer.byteLength(fake.requests[0].raw) <= 4096);
    assert.equal(opened(0).agents.length, 5);
    assert.equal("title" in opened(0).agents[0], false);
  });

  test("each 413 sheds more, then fails with nothing left", async () => {
    const { apns } = await configured(answering(413, "PayloadTooLarge"));
    const agents = [agent({ rows: [[{ text: "app" }]] })];

    await assert.rejects(apns.sendActivity(DEVICE, content(agents), REQUEST), failsWith("too_large"));

    assert.equal(fake.requests.length, 4);
    assert.deepEqual([0, 1, 2, 3].map((i) => opened(i).agents.map((entry) => ["title" in entry, "rows" in entry])), [
      [[true, true]],
      [[false, true]],
      [[false, false]],
      [],
    ]);
  });

  test("410 reads as pruned", async () => {
    const { apns } = await configured(answering(410, "Unregistered"));
    assert.equal(await apns.sendActivity(DEVICE, content([agent()]), REQUEST), "pruned");
  });

  test("shares the provider token with alerts", async () => {
    const { key, apns } = await configured();
    await apns.sendAlert(DEVICE, "E", "C");
    await apns.sendActivity(OTHER_DEVICE, content([]), REQUEST);
    const [first, second] = fake.requests.map((request) => providerClaims(request, key.publicKey).jwt);
    assert.equal(second, first);
  });
});
