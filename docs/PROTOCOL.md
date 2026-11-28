# Dispatch connector · protocol (version 2)

How Dispatch System and a consolidator's connector talk. The connector lives on
the consolidator's server, next to their CMS, and is the only thing that writes
to their database (new rows in `invoicestatuses`, and `activity_log`).

## Signing (every request except /pair)

```
X-Connector-Time:      1795813200                       (unix seconds, ±300 s)
X-Connector-Signature: sha256=<hex>
  <hex> = HMAC_SHA256(secret, time + "\n" + METHOD + "\n" + /path?query + "\n" + sha256_hex(body))
```

- **Push** (Dispatch → connector) also sends `Authorization: Bearer <token>`.
- **Pull** (connector → Dispatch) sends `X-Connector-Key: <key_id>` instead (the
  connector keeps only a hash of the token). Dispatch signs its **answer** the
  same way with METHOD = `RESPONSE` and the request path (no query); the
  connector refuses an answer without a valid signature.
- Optional IP lock on the connector: `DISPATCH_ALLOWED_IPS` + the switch in Settings.

## Pairing

1. On the connector: `php artisan connector:install` (or Admin → Pairing and tokens → New pairing code)
   shows a code like `K7Q-29M` (10 minutes, works once, 5 wrong tries stop it).
2. Dispatch System → Settings → Consolidator connections: connector URL + code.
3. Dispatch calls `POST /api/v1/pair` `{code, dispatch_url, dispatch_name}` →
   `201 {token, secret, key_id, connector: {name, version, mode, location_code, location_name}}`.
   Token and secret are shown only this once; Dispatch keeps them encrypted.
   A new pairing revokes the old one.

## Connector endpoints (push mode, all signed)

| Method | Path | Body / query | Answer |
|---|---|---|---|
| GET | /api/v1/health | | status, mode, version, location, CMS check, warnings |
| GET | /api/v1/statuses | | `{statuses: [{id, branch_id, description, is_active, is_broker, code}], ph_branch_id, mapping}` |
| PUT | /api/v1/mapping | `{rows: [{key, trackstatus_id, skip}]}` | replaces the whole copy; `{saved, retried}` |
| POST | /api/v1/events | `{events: [event, …]}` (max 200) | `{results: [{id, result, message, trackstatus_id, row_id}]}` same order |
| GET | /api/v1/results | `?since=ISO8601` | events whose result changed (retries, mapping) |
| GET | /api/v1/track | `?invoice=0110457` | that box's history in their CMS, newest first (max 100): `{found, generated_invoice, manual_invoice, rows: [{row_id, date, status_id, status, abroad, by: staff|dispatch, location, remarks}]}` |
| POST | /api/v1/track | `{invoices: [...]}` (max 500) | the newest status of each: `{boxes: {"0110457": {found, latest: {row_id, date, status_id, status, abroad, by, location}}}}` |

Tracking is read only and needs push mode (Dispatch System must reach the connector).
It sends no sender or receiver details. `by_name` is their staff user's name (switch "Share staff names with Dispatch System", on by default) or, for rows the connector added, "Dispatch System · person (role)".

## Pull mode (`CONNECTOR_MODE=pull`) — endpoints on Dispatch System

| Method | Path | Answer |
|---|---|---|
| GET | /api/connector/v1/events?after=CURSOR&limit=100 | `{events: [...], cursor: "…", more: bool}` |
| POST | /api/connector/v1/results | body `{results: [...]}` |

Also on Dispatch System (signed the same way, both modes; optional — a 404 just means "not offered"):

| Method | Path | Answer |
|---|---|---|
| GET | /api/connector/v1/hello | `{latest_version, min_version, features: {explain: bool}}` (asked every hour) |
| POST | /api/connector/v1/explain | body `{topic: health|audit, text, version, location_code}` → `{answer}` or `{message}` (AI, with Dispatch System's key and limits) |

## Event

```json
{
  "id": "01JD5W3K7Q-29M",            // unique; the same id twice is written once
  "code": "ds.delivered",            // see the list below
  "place": "Tarlac",                 // optional: picks a place mapping (ds.transfer@tarlac)
  "label": "Transfer to warehouse · Tarlac",
  "invoice": "0110457",              // their generated or manual invoice (leading 0 optional)
  "location_code": "01",             // must be this connector's location code
  "at": "2026-11-27T15:42:00+08:00",
  "by": {"name": "Juan Dela Cruz", "role": "driver"},
  "location": "CAVITE HUB",          // their "location" column
  "trip": "011399", "note": null,
  "corrects": null, "reason": null   // undo: id of the wrong event + why
}
```

Codes (Dispatch System owns this list; the consolidator maps each one):

```
ds.unloaded                 Unload container (place: warehouse)
ds.transfer                 Transfer to warehouse (place: Tarlac, Isabela, Benguet, Region 2)
ds.return_to_warehouse      Return to warehouse
ds.to_port / ds.sailing / ds.arrived_port     Sea shipment (place: Visayas, Mindanao)
ds.partner_hub              Arrived at partner hub (place: Oriental Mindoro, Masbate, …)
ds.to_agent / ds.at_agent   Handed to / arrived at agent (place: Palawan)
ds.load.1 / ds.load.2 / ds.load.3              Load on truck, 1st/2nd/3rd try
ds.back_to_hub.2 / ds.back_to_hub.3            Not delivered, back to hub
ds.delivered / ds.delivered_damaged
ds.waiting_next_try / ds.correction
```

Mapping key = `code` or `code@place` (place in lower case, spaces → `_`).
Lookup order: exact place → any place → their status whose `code` column is the key
→ a new status (only if "Let Dispatch System add new statuses" is on) → waits as `needs_mapping`.

## Results

| result | meaning | Dispatch System should |
|---|---|---|
| saved | row added (`row_id`) | done |
| skipped | the box already has it today, or mapping says Don't send | done |
| refused | bad event, or another consolidator's location code | fix and send a new event |
| needs_mapping | no status for this key yet | map it; the connector sends it right after |
| not_found | box not in their CMS yet | nothing; retried every 10 min for 7 days |
| failed | database error, or the box was busy | nothing; retried |
| busy | not done: the batch hit the time limit (20 s) | send the same event again (nothing stored) |

Overload: one batch at a time per connector (a second one gets `503` with
`Retry-After: 15`); a batch stops after 20 s and answers the rest `busy`
(`Retry-After: 10`); one box is written by one request at a time; an event
older than the newest status Dispatch System already wrote for that box is
`skipped`, so a late retry never shows as the newest status.

## What the customer sees

Their tracking page shows the status and the `remarks` column, so the connector
keeps it plain: `remarks` holds only `note` (text meant for the customer).
Names, roles, trip numbers and reasons go to their `activity_log` and the
connector's audit log (for staff), never to `remarks`.

Undo (`corrects`): with "Remove its own wrong row when Dispatch System undoes a
status" on (default) and DELETE granted on `invoicestatuses`, the wrong row is
removed (only a row the connector added, checked by id and the Dispatch System
user) and the right status is added if it is not already the newest. Without
DELETE, a plain row with the right status is added after it, with no
"correction" text. Dispatch System also holds Delivered / Unload / Transfer for
10 minutes before sending, so most mistakes never reach the CMS.

The box already has the same status on the same day (any row, staff or
Dispatch): the event is `skipped`.
