#!/usr/bin/env node
// End-to-end benchmark of the 2-RTT Noise IK fast-edge transport against the
// local live cmux.sock at 0ms, 25ms, and 60ms simulated RTT (median of 3 warm
// cache-hit trials with warm standby worker + streaming Z_SYNC_FLUSH deflate).
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createConnection, createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { performance } from "node:perf_hooks";
import { fileURLToPath } from "node:url";
import { constants as zlibConstants, createInflateRaw, deflateRawSync, inflateRawSync } from "node:zlib";

import {
  NoiseIKInitiator,
  createLengthFrameDecoder,
  encodeFrame,
  generateKeyPair,
  startFastEdgeServer,
} from "../../plugin/helper/kevind/index.js";

const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const swiftSrc = readFileSync(
  join(REPO_ROOT, "Sources/Heeler/Transport/Cmux/CmuxHostLoop+Script.swift"),
  "utf8",
);
const m = swiftSrc.match(/static let program = #"""\n([\s\S]*?)\n"""#/);
if (!m) throw new Error("CmuxHostLoop.program not found");
const program = m[1];
const scriptHash = createHash("sha256").update(program, "utf8").digest("hex").slice(0, 16);
const compressedB64 = deflateRawSync(Buffer.from(program, "utf8")).toString("base64");

function startDelayProxy(targetPort, rttMs) {
  const oneWay = rttMs / 2;
  let turns = 0;
  let bytesC2S = 0;
  let bytesS2C = 0;
  let lastDir = null;

  const srv = createServer((client) => {
    client.setNoDelay(true);
    const openUpstream = () => {
      const upstream = createConnection({ host: "127.0.0.1", port: targetPort });
      upstream.setNoDelay(true);

      const forward = (src, dst, dir) => {
        src.on("data", (chunk) => {
          if (dir === "C->S") bytesC2S += chunk.length;
          else bytesS2C += chunk.length;
          if (dir !== lastDir) {
            turns += 1;
            lastDir = dir;
          }
          if (oneWay > 0) {
            setTimeout(() => {
              if (!dst.destroyed) dst.write(chunk);
            }, oneWay);
          } else if (!dst.destroyed) {
            dst.write(chunk);
          }
        });
        src.on("end", () => {
          if (oneWay > 0) setTimeout(() => !dst.destroyed && dst.end(), oneWay);
          else if (!dst.destroyed) dst.end();
        });
        src.on("error", () => dst.destroy());
      };
      forward(client, upstream, "C->S");
      forward(upstream, client, "S->C");
    };
    if (rttMs > 0) setTimeout(openUpstream, rttMs); // TCP SYN/SYN-ACK = 1 RTT
    else openUpstream();
  });

  return new Promise((resolvePromise) => {
    srv.listen(0, "127.0.0.1", () => {
      resolvePromise({
        port: srv.address().port,
        stats: () => ({ turns, bytesC2S, bytesS2C }),
        close: () => srv.close(),
      });
    });
  });
}

async function runBench(edgePort, serverPub, clientKey, rttMs) {
  const proxy = await startDelayProxy(edgePort, rttMs);
  try {
    const t0 = performance.now();
    return await new Promise((resolvePromise, reject) => {
      const socket = createConnection({ host: "127.0.0.1", port: proxy.port });
      socket.setNoDelay(true);
      const decoder = createLengthFrameDecoder();
      const initiator = new NoiseIKInitiator({ localStatic: clientKey, remoteStaticPub: serverPub });
      let tx = null;
      let rx = null;
      let ack = null;
      let buf = "";
      let tConnected = null;
      let tInventory = null;
      let tGrid = null;
      let gen = null;
      const streamInflater = createInflateRaw();
      let inflChain = Promise.resolve();

      socket.once("connect", () => {
        const msg1 = initiator.writeMessage1(
          Buffer.from(
            JSON.stringify({
              v: 1,
              client: "bench-fast-edge",
              ts: Date.now(),
              script_hash: scriptHash,
              compress: true,
              compress_stream: true,
            }),
            "utf8",
          ),
        );
        socket.write(encodeFrame(msg1));
      });

      const sendFrame = (data) => {
        const payload = ack?.compress ? Buffer.concat([Buffer.from([0x00]), data]) : data;
        socket.write(encodeFrame(tx.encrypt(payload)));
      };

      const processText = (text) => {
        buf += text;
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, nl);
          buf = buf.slice(nl + 1);
          if (!line) continue;
          const now = performance.now() - t0;
          const ev = JSON.parse(line);
          if (ev.t === "connected" && tConnected === null) {
            tConnected = now;
            gen = ev.gen;
          } else if (ev.t === "inventory" && tInventory === null) {
            tInventory = now;
            let surface = null;
            for (const w of ev.workspaces || []) {
              for (const t of w.terminals || []) {
                if (t.is_ready) {
                  surface = t.id;
                  break;
                }
              }
              if (surface) break;
            }
            if (surface) {
              const cmd =
                JSON.stringify({
                  cmd: "attach",
                  id: 1,
                  gen,
                  deadline: Date.now() / 1000 + 10,
                  surface_id: surface,
                }) + "\n";
              sendFrame(Buffer.from(cmd, "utf8"));
            } else {
              streamInflater.destroy();
              socket.end();
              resolvePromise(null);
            }
          } else if (ev.t === "grid" && tGrid === null) {
            tGrid = now;
            const st = proxy.stats();
            streamInflater.destroy();
            socket.end();
            resolvePromise({
              cached: ack.script_cached,
              connected: tConnected,
              inventory: tInventory,
              firstGrid: tGrid,
              turns: st.turns,
              txKB: st.bytesC2S / 1024,
              rxKB: st.bytesS2C / 1024,
            });
            return;
          }
        }
      };

      socket.on("data", (chunk) => {
        for (const frame of decoder.push(chunk)) {
          if (ack === null) {
            const res = initiator.readMessage2(frame);
            tx = res.txCipher;
            rx = res.rxCipher;
            ack = JSON.parse(res.payload.toString("utf8"));
            if (!ack.script_cached) {
              sendFrame(Buffer.from(compressedB64 + "\n", "utf8"));
            }
            continue;
          }
          const rawPlain = rx.decrypt(frame);
          if (ack.compress && rawPlain[0] === 0x02) {
            const body = rawPlain.subarray(1);
            inflChain = inflChain.then(
              () =>
                new Promise((resInfl, rejInfl) => {
                  const parts = [];
                  const onD = (c) => parts.push(c);
                  streamInflater.on("data", onD);
                  streamInflater.write(body);
                  streamInflater.flush(zlibConstants.Z_SYNC_FLUSH, (err) => {
                    streamInflater.off("data", onD);
                    if (err) return rejInfl(err);
                    processText(Buffer.concat(parts).toString("utf8"));
                    resInfl();
                  });
                }),
            );
            continue;
          }
          const decoded = ack.compress
            ? rawPlain[0] === 0x01
              ? inflateRawSync(rawPlain.subarray(1))
              : rawPlain.subarray(1)
            : rawPlain;
          processText(decoded.toString("utf8"));
        }
      });
      socket.once("error", reject);
    });
  } finally {
    proxy.close();
  }
}

function median(arr) {
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

function printRow(label, rttMs, res) {
  console.log(
    `  [${label.padEnd(16)} RTT=${String(rttMs).padStart(3)}ms cached=${String(res.cached).padEnd(5)}] ` +
      `connected=${res.connected.toFixed(1).padStart(6)}ms  inventory=${res.inventory.toFixed(1).padStart(6)}ms  ` +
      `first_grid=${res.firstGrid.toFixed(1).padStart(6)}ms  turns=${String(res.turns).padStart(2)} (~${(res.turns / 2 + 1).toFixed(1)} RTTs)  ` +
      `tx=${res.txKB.toFixed(1)}KB rx=${res.rxKB.toFixed(1)}KB`,
  );
}

const dir = mkdtempSync(join(tmpdir(), "kevin-fe-bench-"));
const stateDir = join(dir, "state");
const clientKey = generateKeyPair();
writeFileSync(
  join(dir, "fast-edge-clients.json"),
  JSON.stringify({ v: 1, clients: [{ public_key: clientKey.publicKey.toString("base64") }] }),
);

const server = startFastEdgeServer({
  directory: dir,
  env: { ...process.env, XDG_STATE_HOME: stateDir },
  host: "127.0.0.1",
  port: 0,
});

try {
  const { port } = await server.ready;
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  console.log("=== Noise IK 2-RTT Fast-Edge (Standby + Compressed) -> Live cmux.sock (median of 3 warm trials) ===");
  const miss = await runBench(port, server.publicKey, clientKey, 0);
  if (miss) printRow("FAST-EDGE MISS", 0, miss);
  for (const rtt of [0, 25, 60]) {
    const samples = [];
    for (let i = 0; i < 3; i += 1) {
      await sleep(300);
      const r = await runBench(port, server.publicKey, clientKey, rtt);
      if (r) samples.push(r);
    }
    if (samples.length) {
      printRow("FAST-EDGE HIT", rtt, {
        cached: samples[0].cached,
        connected: median(samples.map((x) => x.connected)),
        inventory: median(samples.map((x) => x.inventory)),
        firstGrid: median(samples.map((x) => x.firstGrid)),
        turns: median(samples.map((x) => x.turns)),
        txKB: median(samples.map((x) => x.txKB)),
        rxKB: median(samples.map((x) => x.rxKB)),
      });
    }
  }
} finally {
  server.close();
  rmSync(dir, { recursive: true, force: true });
}
