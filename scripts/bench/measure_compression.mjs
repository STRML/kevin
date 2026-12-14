#!/usr/bin/env node
// Read-only measurement of raw vs per-frame deflate vs stateful Z_SYNC_FLUSH
// across live cmux.sock inventory + grid frames and HTTP/WS gzip-1 payloads.
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { constants as zlibConstants, createDeflateRaw, deflateRawSync, gzipSync } from "node:zlib";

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

function deflateStreamChunks(buffers) {
  return new Promise((resolvePromise, reject) => {
    const def = createDeflateRaw({ level: 1 });
    const sizes = [];
    let chain = Promise.resolve();
    for (const buf of buffers) {
      chain = chain.then(
        () =>
          new Promise((res, rej) => {
            let n = 0;
            const onData = (c) => {
              n += c.length;
            };
            def.on("data", onData);
            def.write(buf);
            def.flush(zlibConstants.Z_SYNC_FLUSH, (err) => {
              def.off("data", onData);
              if (err) return rej(err);
              sizes.push(n);
              res();
            });
          }),
      );
    }
    chain
      .then(() => {
        def.destroy();
        resolvePromise(sizes);
      })
      .catch((e) => {
        def.destroy();
        reject(e);
      });
  });
}

const dir = mkdtempSync(join(tmpdir(), "kevin-comp-meas-"));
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
  const captured = [];

  await new Promise((resolvePromise, reject) => {
    const socket = createConnection({ host: "127.0.0.1", port });
    const decoder = createLengthFrameDecoder();
    const initiator = new NoiseIKInitiator({ localStatic: clientKey, remoteStaticPub: server.publicKey });
    let tx = null;
    let rx = null;
    let ack = null;
    let buf = "";
    let gen = null;
    const surfaces = [];
    let attachedIdx = 0;

    socket.once("connect", () => {
      const msg1 = initiator.writeMessage1(
        Buffer.from(JSON.stringify({ v: 1, client: "meas-comp", ts: Date.now(), script_hash: scriptHash }), "utf8"),
      );
      socket.write(encodeFrame(msg1));
    });

    socket.on("data", (chunk) => {
      for (const frame of decoder.push(chunk)) {
        if (ack === null) {
          const res = initiator.readMessage2(frame);
          tx = res.txCipher;
          rx = res.rxCipher;
          ack = JSON.parse(res.payload.toString("utf8"));
          if (!ack.script_cached) {
            socket.write(encodeFrame(tx.encrypt(Buffer.from(compressedB64 + "\n", "utf8"))));
          }
          continue;
        }
        buf += rx.decrypt(frame).toString("utf8");
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, nl);
          buf = buf.slice(nl + 1);
          if (!line) continue;
          const ev = JSON.parse(line);
          captured.push({ type: ev.t, buf: Buffer.from(line + "\n", "utf8") });
          if (ev.t === "connected") {
            gen = ev.gen;
          } else if (ev.t === "inventory" && surfaces.length === 0) {
            for (const w of ev.workspaces || []) {
              for (const t of w.terminals || []) {
                if (t.is_ready) surfaces.push(t.id);
              }
            }
            const nextS = surfaces[0];
            if (!nextS) {
              socket.end();
              return resolvePromise();
            }
            const cmd =
              JSON.stringify({ cmd: "attach", id: 1, gen, deadline: Date.now() / 1000 + 10, surface_id: nextS }) + "\n";
            socket.write(encodeFrame(tx.encrypt(Buffer.from(cmd, "utf8"))));
          } else if (ev.t === "grid") {
            attachedIdx += 1;
            if (attachedIdx < Math.min(4, surfaces.length)) {
              const nextS = surfaces[attachedIdx];
              const cmd =
                JSON.stringify({
                  cmd: "attach",
                  id: attachedIdx + 1,
                  gen,
                  deadline: Date.now() / 1000 + 10,
                  surface_id: nextS,
                }) + "\n";
              socket.write(encodeFrame(tx.encrypt(Buffer.from(cmd, "utf8"))));
            } else {
              socket.end();
              return resolvePromise();
            }
          }
        }
      }
    });
    socket.once("error", reject);
  });

  const inv = captured.find((c) => c.type === "inventory");
  const grids = captured.filter((c) => c.type === "grid");
  const seq = [...captured.filter((c) => c.type === "connected" || c.type === "inventory" || c.type === "grid")];
  if (grids[0]) {
    const edited = Buffer.from(grids[0].buf.toString("utf8").replace("0", "1"), "utf8");
    seq.push({ type: "grid_redraw", buf: edited });
  }
  if (inv) {
    seq.push({ type: "inventory_refresh", buf: inv.buf });
  }

  const streamSizes = await deflateStreamChunks(seq.map((x) => x.buf));
  let totalRaw = 0;
  let totalPerFrame = 0;
  let totalStream = 0;

  console.log("=== Live cmux.sock Compression Ratios (Raw vs Per-Frame vs Streaming Z_SYNC_FLUSH) ===");
  for (let i = 0; i < seq.length; i += 1) {
    const raw = seq[i].buf.length;
    const perFrame = raw >= 512 ? deflateRawSync(seq[i].buf, { level: 1 }).length : raw;
    const stream = streamSizes[i];
    totalRaw += raw;
    totalPerFrame += perFrame;
    totalStream += stream;
    console.log(
      `  ${seq[i].type.padEnd(18)} raw=${String(raw).padStart(7)}B  ` +
        `per_frame=${String(perFrame).padStart(6)}B (${(raw / perFrame).toFixed(1)}x)  ` +
        `stream=${String(stream).padStart(6)}B (${(raw / stream).toFixed(1)}x)`,
    );
  }
  console.log(
    `  TOTAL              raw=${String(totalRaw).padStart(7)}B  ` +
      `per_frame=${String(totalPerFrame).padStart(6)}B (${(totalRaw / totalPerFrame).toFixed(1)}x, -${((1 - totalPerFrame / totalRaw) * 100).toFixed(1)}%)  ` +
      `stream=${String(totalStream).padStart(6)}B (${(totalRaw / totalStream).toFixed(1)}x, -${((1 - totalStream / totalRaw) * 100).toFixed(1)}%)`,
  );

  if (inv) {
    const gz = gzipSync(inv.buf, { level: 1 }).length;
    console.log(
      `  HTTP/WS gzip-1 on live inventory: ${inv.buf.length}B -> ${gz}B (${(inv.buf.length / gz).toFixed(1)}x, -${((1 - gz / inv.buf.length) * 100).toFixed(1)}%)`,
    );
  }
} finally {
  server.close();
  rmSync(dir, { recursive: true, force: true });
}
