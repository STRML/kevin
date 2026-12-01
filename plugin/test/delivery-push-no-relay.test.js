import { afterEach, suite, test } from "node:test";
import assert from "node:assert/strict";

import { sendAlertPush, sendLiveActivityPush } from "../src/delivery/push.js";

const realFetch = globalThis.fetch;
let calls;

afterEach(() => {
  globalThis.fetch = realFetch;
});

function stubFetch() {
  calls = [];
  globalThis.fetch = async (...args) => {
    calls.push(args);
    return { ok: true, status: 200, text: async () => "" };
  };
}

suite("a sender with no relay", () => {
  for (const relayUrl of [null, undefined, ""]) {
    test(`posts nothing for ${JSON.stringify(relayUrl)}`, async () => {
      stubFetch();

      await assert.rejects(
        sendAlertPush(relayUrl, { token: "abcdef0123456789", env: "sandbox" }, "envelope", "collapse", 1),
        /no relay is configured/,
      );
      await assert.rejects(
        sendLiveActivityPush(relayUrl, { token: "abcdef0123456789" }, 1),
        /no relay is configured/,
      );
      assert.equal(calls.length, 0);
    });
  }

  test("still posts to a relay that is configured", async () => {
    stubFetch();

    const outcome = await sendAlertPush(
      "https://relay.example.com", { token: "abcdef0123456789", env: "sandbox" }, "envelope", "collapse", 1);

    assert.equal(outcome, "ok");
    assert.equal(calls.length, 1);
    assert.equal(calls[0][0], "https://relay.example.com/push");
  });
});
