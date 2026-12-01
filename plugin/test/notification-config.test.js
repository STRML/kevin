import { afterEach, suite, test } from "node:test";
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { RETIRED_RELAY_HOSTS, readNotificationConfig } from "../src/notification-config.js";

let configDir;

afterEach(() => {
  if (configDir) rmSync(configDir, { recursive: true, force: true });
  configDir = undefined;
});

function writeConfig(config) {
  configDir = mkdtempSync(join(tmpdir(), "notification-config-"));
  mkdirSync(configDir, { recursive: true });
  writeFileSync(join(configDir, "notify.json"), JSON.stringify(config));
}

suite("notification config", () => {
  test("names no relay when notify.json is absent", () => {
    configDir = mkdtempSync(join(tmpdir(), "notification-config-"));

    assert.equal(readNotificationConfig(configDir).relayUrl, null);
  });

  test("preserves an explicit custom relay and normalizes trailing slashes", () => {
    writeConfig({ relay_url: " https://relay.example.com/// " });

    assert.equal(readNotificationConfig(configDir).relayUrl, "https://relay.example.com");
  });

  test("the upstream relay is among the retired hosts", () => {
    assert.ok(RETIRED_RELAY_HOSTS.has("heeler-apns.bybee.dev"));
  });

  for (const host of RETIRED_RELAY_HOSTS) {
    for (const url of [`https://${host}/`, `http://${host.toUpperCase()}:443/push`]) {
      test(`reads ${url} as naming no relay`, () => {
        writeConfig({ relay_url: url });

        assert.equal(readNotificationConfig(configDir).relayUrl, null);
      });
    }
  }

  for (const url of [
    "https://heeler-apns.bybee.dev./",
    "https://HEELER-APNS.BYBEE.DEV..:443",
    "heeler-apns.bybee.dev",
    "relay.example.com",
    "ftp://relay.example.com",
    "file:///tmp/relay",
    "not a url",
  ]) {
    test(`reads ${url} as naming no relay`, () => {
      writeConfig({ relay_url: url });

      assert.equal(readNotificationConfig(configDir).relayUrl, null);
    });
  }

  test("uses the documented debounce and retry defaults", () => {
    configDir = mkdtempSync(join(tmpdir(), "notification-config-"));

    assert.deepEqual(readNotificationConfig(configDir), {
      relayUrl: null,
      debounceMs: 5000,
      activityDebounceMs: 1500,
      retryDelayMs: 1000,
    });
  });

  test("preserves an explicit activity debounce override", () => {
    writeConfig({ activity_debounce_ms: 250 });

    assert.equal(readNotificationConfig(configDir).activityDebounceMs, 250);
  });
});
