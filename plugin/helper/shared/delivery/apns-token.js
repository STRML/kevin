// The APNs provider token, an ES256 JWT. Apple refuses one older than an hour
// and throttles a key that signs more often than every 20 minutes, so one token
// is reused for 50 minutes.

import { sign } from "node:crypto";

const REUSE_MS = 50 * 60 * 1000;
const RESIGN_FLOOR_MS = 20 * 60 * 1000;

const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");

function signToken({ key, keyId, teamId }, nowMs) {
  const input = `${encode({ alg: "ES256", kid: keyId })}.${encode({ iss: teamId, iat: Math.floor(nowMs / 1000) })}`;
  const signature = sign("sha256", Buffer.from(input), { key, dsaEncoding: "ieee-p1363" });
  return `${input}.${signature.toString("base64url")}`;
}

export function providerTokens(now) {
  let cached = null;

  return {
    for(config) {
      // Only a different signer signs early: Apple throttles each key that signs often.
      const isStale = cached?.signer !== config.signer || now() - cached.signedAt >= REUSE_MS;
      if (isStale) cached = { signer: config.signer, signedAt: now(), token: signToken(config, now()) };
      return cached.token;
    },
    /** After APNs calls `token` expired: whether a new one may be signed yet. */
    discard(token) {
      if (cached?.token !== token) return true;
      if (now() - cached.signedAt < RESIGN_FLOOR_MS) return false;
      cached = null;
      return true;
    },
  };
}
