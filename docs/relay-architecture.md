# VeilGrid Relay — architecture (proposal)

Status: proposed. Phase 1 (app-side) does not depend on this document.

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

- **Honest-but-curious relay:** sees family id, sender address, timestamps and
  envelope sizes; never positions, names or message contents.
- **Compromised relay:** can drop or withhold envelopes, cannot forge them.
  Replays are rejected by nonce + timestamp checks.
- **Network attacker:** TLS only; no cleartext fallback.
- **Lost device:** identity key lives in the protected store; a family rekey
  removes the device going forward.

## Identity and auth

- The Veilid keypair (VLD0) is the root of identity. The stable address is the
  DHT record key; the public key is derived from it.
- `POST /v1/challenge {address}` → short-lived nonce.
- `POST /v1/session {address, nonce, signature}` → access token (15 min) and
  refresh token. The server pins the public key on first use.
- No passwords, no email. The same identity works in P2P and relay modes.

## Family key and invites

- The first member creates a family: random `family_id` (UUID) and a random
  32-byte `family_key` (AES-256-GCM).
- Invites carry the relay URL, `family_id`, and `family_key` in the URL
  **fragment** (`#k=…`), so the key never reaches the relay or its logs.
- Members receive the key by scanning the invite; the relay is never given it.
- Leaving/removing a member triggers a family rekey for future envelopes.

## Envelope

```json
{
  "v": 1,
  "family": "<uuid>",
  "sender": "<veilid address>",
  "ts": "2026-11-30T17:00:00Z",
  "nonce": "<base64 12 bytes>",
  "ciphertext": "<base64 AES-256-GCM>",
  "sig": "<base64 signature over the canonical envelope>"
}
```

- AAD binds `v | family | sender | ts | nonce`.
- Inner plaintext is the existing VeilGrid payload (`location`, `profile`,
  `sos`, `place`, `ack`, …).
- Maximum envelope size 16 KB; avatars use the same encryption with a
  per-family blob key.
- Server dedupes on `(sender, nonce)` and rejects timestamps outside ±10 min.

## API (v1)

| Method | Path | Purpose |
|---|---|---|
| POST | `/v1/challenge` | nonce for a Veilid address |
| POST | `/v1/session` | verify signature, issue tokens |
| POST | `/v1/refresh` | rotate access token |
| POST | `/v1/families` | create family (returns id) |
| POST | `/v1/families/{id}/join` | register this device in a family |
| POST | `/v1/envelopes` | store an encrypted envelope |
| GET | `/v1/envelopes?since=&until=&limit=` | fetch/drain (long-poll ≤ 30 s) |
| POST | `/v1/presence` | last-seen heartbeat (no coordinates) |
| GET | `/v1/families/{id}/members` | addresses, roles, last seen |
| POST | `/v1/push/register` | UnifiedPush endpoint/topic |
| GET | `/view` | static read-only web viewer |
| GET | `/healthz` | liveness |

Envelopes are the only place location data exists, and only as ciphertext.

## Data model

- `families(id, name, created_at)`
- `members(family_id, address, pubkey, role, joined_at, last_seen, push_endpoint)`
- `envelopes(id, family_id, sender, ts, nonce, ciphertext, expires_at)`
- `invites(code, family_id, created_at, expires_at)` — optional; the key is the
  real capability.

Indexes on `(family_id, ts)` and `(family_id, sender)`. Retention default:
7 days of history, latest position retained until superseded (or 30 days).

## Push and wake

- One UnifiedPush/ntfy topic per device, registered with the relay.
- On a new envelope the relay sends an **empty wake ping**; no payload.
- The client fetches and decrypts.
- Fallback: WorkManager poll every 5–15 minutes where push is unavailable.

## App behavior

Modes:

- `relay` — default once stable. Upload via HTTPS; no Veilid node needed in the
  background. Target: <1 mAh/h parked with GPS off.
- `p2p` — today’s behavior, no server.
- `hybrid` — relay for store-and-forward, direct P2P as a fast path.

Background uploader:

- Location foreground service + WorkManager; encrypted envelope outbox with
  exponential backoff; HTTP 201 is the delivery ack.
- No dependence on a foreground screen (the OpenFamily failure we observed).

Receipts and history:

- Recipients post an encrypted `ack`; senders show delivered/seen.
- History is `GET /v1/envelopes` over a time range, decrypted locally, with map
  playback; nothing is decrypted server-side.
- The web viewer fetches ciphertext and decrypts in the browser with WebCrypto,
  using a key pasted by the user (or from the URL fragment).

## Deployment

- Separate Proxmox VM/CT: Debian 12, 2 vCPU / 2 GB / 16 GB, Docker Compose
  (Caddy + Go relay + Postgres).
- **TLS:** a public hostname with Let’s Encrypt (DNS-01) is required for normal
  phones. The internal CA only works on rooted devices (the OpenFamily test).
- No plaintext request logs; retention configurable; Postgres backups.
- The relay has no access to family keys, so a server compromise does not leak
  positions.

## Privacy summary

Visible to the relay: family id, sender address, timestamps, envelope sizes,
source IPs. Not visible: positions, names, places, SOS text, avatars, history
content.

## Rollout

1. **Phase 1 (app-only):** delivery receipts, pending-link UI, battery/last-seen
   status, place event log, adaptive sync backoff.
2. **Phase 2:** relay MVP (auth, envelopes, latest position, history), feature
   flag.
3. **Phase 3:** web viewer, push, background uploader, battery measurements.
4. **Phase 4:** relay default, P2P fallback, migration and rekey flow.

## Open questions

- Public hostname/certificate for the family relay.
- Retention default (7 days proposed).
- Avatar transport (inline encrypted blob vs separate endpoint).
- Push host (self-hosted ntfy vs UnifiedPush distributor).
- Rekey policy when a member leaves.
