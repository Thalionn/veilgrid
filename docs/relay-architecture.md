# VeilGrid Relay — architecture

Status: MVP implemented (app-side client + Go relay). Relay is experimental and
off by default. History, web viewer and push are not implemented yet.

## Goals

- Reliable delivery, history, and a web viewer for a family, on infrastructure
  the family runs.
- End-to-end encryption: the relay stores and forwards ciphertext only.
- Identity stays the Veilid key — no email/password account.
- Relay becomes the default once stable; direct P2P remains a fallback.

## Non-goals

- Public social graph, ads, telemetry, vendor cloud.
- Email addresses as identity or recovery.

## Threat model

- **Honest-but-curious relay:** sees family id, sender address, recipient
  address, timestamps and envelope sizes; never positions, names or message
  contents.
- **Compromised relay:** can drop or withhold envelopes, cannot forge them.
  Relayed messages are still signed and verified end to end; replays are
  rejected by nonce + timestamp checks.
- **Family member holding the family key:** can decrypt all family traffic and
  could post envelopes attributed to another member at the relay level. The
  signed inner payload is what the receiving app trusts, so forging a receipt
  or a fix still fails signature verification.
- **Network attacker:** TLS only; no cleartext fallback.
- **Lost device:** identity key lives in the protected store; removing a device
  requires a family rekey (not implemented).

## Identity and auth

- The Veilid keypair (VLD0) is the identity. The stable address is
  `VLD0:<record key>:<owner public key>`.
- The invite code carries a **family invite token**; it only authorises
  joining. On create/join the relay issues a **per-device token**, bound to the
  device's address, which is used for every API call. Tokens are stored as
  SHA-256 hashes.
- `POST /v1/families/{id}/rotate` replaces the invite token (new joins need the
  new code; connected devices keep working).
- An admin device can remove another device: its token is deleted, the address
  is marked revoked, and the invite token is rotated so it cannot re-join with
  the old code. `unrevoke` restores it for a later join.
- The server also exposes `/v1/challenge` and `/v1/session` (signed challenge),
  but the app does not use them: Veilid's `signWithKeyPair` output is not raw
  Ed25519 over the canonical string, so the server cannot verify it without the
  Veilid stack. The challenge flow stays as the intended replacement.
- Membership is still tracked per address: posting requires the address to be
  registered in `members` (the app joins automatically on start).

## Family key and invites

- The first member creates a family: random `family_id` (UUID), a random 32-byte
  `family_key` (AES-256-GCM), and the family token.
- The invite code is base64url of `{"u": relay URL, "f": family id, "k": family
  key, "t": family token}`, shown as one paste-able string in Settings →
  Network. It is a secret: the key and token must not be logged or published.
- Members get the key from the invite; the relay is never given it.
- Leaving/removing a member requires a family rekey (not implemented).

## Envelope

Outer envelope (stored by the relay):

```json
{
  "family": "<uuid>",
  "from": "<veilid address>",
  "ts": "2026-11-30T17:00:00Z",
  "nonce": "<base64url, unique per envelope>",
  "ciphertext": "<iv base64>:<AES-256-GCM ciphertext base64>",
  "signature": ""
}
```

- `ciphertext` decrypts (family key) to the relay wrapper:
  `{"type":"relay-message","from":…,"to":<recipient>,"payload":{…},"ts":…}`.
- `payload` is the original signed VeilGrid message (`location`, `receipt`).
  Receivers verify it exactly as on the P2P path: contact allowlist, freshness
  (±5 min P2P, up to 24 h relayed), replay nonce, signature over the canonical
  payload. A relayed fix older than the last accepted fix from that contact is
  ignored.
- A message addressed to another device is ignored (`to` check).
- Accepted relayed nonces are kept in a persisted 7-day ledger so a captured
  envelope cannot be replayed after an app restart.
- Server dedupes on `(sender, nonce)` and rejects timestamps more than 10
  minutes in the future. Ciphertext is capped at 32 KB.
- Fetch uses a monotonic `id` cursor (`since_id`), which cannot skip envelopes
  that share a timestamp. The client persists the cursor.

## API (v1)

Implemented:

| Method | Path | Purpose |
|---|---|---|
| GET | `/healthz` | liveness |
| POST | `/v1/families` | create family (returns id + token) |
| POST | `/v1/families/{id}/join` | register this device (token required) |
| GET | `/v1/families/{id}/members` | addresses, roles, last seen |
| POST | `/v1/envelopes` | store an encrypted envelope |
| GET | `/v1/envelopes?family=&since_id=&limit=` | fetch/drain |
| POST | `/v1/presence` | last-seen heartbeat |
| POST | `/v1/challenge`, `/v1/session` | signed-challenge auth (unused by app) |

Planned: `/v1/refresh`, long-poll, `/v1/push/register`, `/view`.

## Data model

- `families(id, name, token, created_at)`
- `members(family_id, address, pubkey, role, joined_at, last_seen, push_endpoint)`
- `envelopes(id, family_id, sender, ts, nonce, ciphertext, sig, created_at)`
- `auth_nonces(address, nonce, expires_at)` for the challenge flow

Indexes on `(family_id, ts)` and `(family_id, id)`. Retention default: 7 days
(`RETENTION_DAYS`), pruned hourly.

## Push and wake

Not implemented. The client polls every 45 seconds while enabled. Planned:
UnifiedPush/ntfy wake ping (empty payload) plus a WorkManager fallback.

## App behavior

Implemented (hybrid):

- Every fix is sent P2P, and while the relay is on it is also mirrored there
  (encrypted with the family key). Mirroring exists because a direct send can
  report success into a stale route that the peer never sees; a failure-only
  fallback missed those. Receipts are mirrored the same way.
- The outbox counts a relayed fix as delivered and clears, instead of retrying
  a dead route forever.
- Receipts are signed payloads on both paths, so "Delivered" means the receiver
  actually accepted the fix — not merely that the relay stored it.
- While the relay is enabled, a parked node skips the Veilid sync windows
  entirely; the relay client polls every two minutes and delivers through the
  relay. The core stays detached but running because signature verification
  uses Veilid's crypto system. Measured: ~0.1 mAh/h parked on the QA phone.
- With the relay off, a parked node shuts the core down and keeps the
  motion/sync-window schedule (~1.7 mAh/h parked).
- Polls run while the app is enabled, including parked windows; no background
  service yet, so a killed app does not poll.

Modes:

- `p2p` — today's behavior, no server (default).
- `hybrid` — relay for store-and-forward, direct P2P as a fast path (current
  experimental mode).
- `relay` — default once stable; no Veilid node needed in the background.
  Target: <1 mAh/h parked with GPS off.

Planned: history over `GET /v1/envelopes` decrypted locally with map playback;
web viewer that fetches ciphertext and decrypts with WebCrypto in the browser.

## Deployment

- Separate Proxmox VM/CT: Debian 12, 2 vCPU / 2 GB / 16 GB, Docker Compose
  (Go relay + Postgres).
- **TLS:** a public hostname with Let's Encrypt (DNS-01) is required for normal
  phones. The internal CA only works on rooted devices.
- The container publishes only `127.0.0.1:8080`; the tunnel is the public path.
- Rate limits: family creation per IP, and per-family limits on joins,
  envelope posts/fetches, members and presence.
- No plaintext request logs; retention configurable; Postgres backups.
- The relay has no access to family keys, so a server compromise does not leak
  positions.

## Privacy summary

Visible to the relay: family id, sender and recipient addresses, timestamps,
envelope sizes, source IPs. Not visible: positions, names, places, SOS text,
avatars, history content.

## Rollout

1. **Phase 1 (app-only):** shipped in 2.3.21 — delivery receipts, pending-link
   UI, battery/last-seen status, place event log, adaptive sync backoff.
2. **Phase 2a/2b:** shipped in 2.3.22 — relay MVP with token auth, automatic
   membership, relayed locations and signed relayed receipts, id cursor.
   **2.3.23** adds mirroring of every fix while the relay is on.
3. **Phase 3:** background cadence/push, battery measurements for relay mode,
   history and web viewer.
4. **Phase 4:** relay default, P2P fallback, migration and rekey flow.

## Open questions

- Public hostname/certificate instead of the temporary tunnel.
- Replace the family token with the signed challenge once Veilid signing is
  understood (or a server-side Veilid verifier exists).
- Retention default (7 days proposed).
- Rekey policy when a member leaves.
- Auth for the outer envelope metadata (currently unauthenticated; the inner
  payload is signed).
