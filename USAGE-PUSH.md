# Push Statistics Webhooks (USAGE-PUSH)

This document describes the **push statistics** feature: configurable schedulers
that periodically POST server and Marzban metrics (plus the full users list) to
one or more webhook endpoints. The payload is a standardized JSON object that is
friendly to Prometheus / Grafana style monitoring pipelines.

A scheduler can also carry the optional [`online` block](#the-online-block):
online keys and users counted by the rules of the old 10-minute monitor that
used to read every panel's database. A receiver builds the same online
monitoring from pushes, without database access to the panels.

It is fully additive — existing notification/webhook behaviour
(`WEBHOOK_ADDRESS` event notifications) is untouched, so you can safely
`marzban update` into it.

---

## Contents

- [Concepts](#concepts)
- [Managing schedulers via the API](#managing-schedulers-via-the-api)
- [Managing schedulers via marzban-cli](#managing-schedulers-via-marzban-cli)
- [Managing schedulers via the dashboard](#managing-schedulers-via-the-dashboard)
- [The push payload](#the-push-payload)
- [The online block](#the-online-block)
- [Verifying the request (secret key + HMAC)](#verifying-the-request-secret-key--hmac)
- [Building a receiver API](#building-a-receiver-api)
- [Prometheus scrape endpoint](#prometheus-scrape-endpoint)
- [Configuration](#configuration)

---

## Concepts

A **scheduler** is an independent webhook target with its own settings:

| Field | Description |
|---|---|
| `name` | Human readable label. |
| `webhook_url` | The HTTP(S) endpoint that receives the push (`POST`). |
| `secret_key` | Optional secret used to authenticate/sign the request. |
| `interval` | Send interval in seconds (minimum `PUSH_SCHEDULER_MIN_INTERVAL`, default 5). |
| `is_enabled` | Enable/disable sending without deleting the scheduler. |
| `include_users` | Whether the full users array is included in the payload. |
| `include_online` | Add the [`online` block](#the-online-block). Default `false`. |
| `include_online_keys` | Put the map of online keys into the block (only with `include_online`). Default `false`. |
| `online_interval` | The block is sent once per this many seconds (minimum `PUSH_SCHEDULER_MIN_INTERVAL`, default `600`). |

You can create **N schedulers**, each pointing to a different webhook, with its
own interval and secret. A background manager reconciles the live jobs with the
database every `JOB_SYNC_PUSH_SCHEDULERS_INTERVAL` seconds (and immediately when
you change something through the API), so enabling, disabling, re-intervaling and
deleting all take effect at runtime without restarting Marzban.

Metrics collection is intentionally cheap: a handful of aggregate SQL queries
(no per-user N+1) plus non-blocking `psutil` sampling, and a short-lived snapshot
cache (`PUSH_METRICS_CACHE_TTL`) shared between schedulers firing at the same
time. Enabling push metrics does not slow down the API.

---

## Managing schedulers via the API

All endpoints require a **sudo admin** bearer token (the same token used by the
rest of the admin API). Base prefix: `/api/notification`.

| Method | Path | Description |
|---|---|---|
| `GET` | `/api/notification/schedulers` | List all schedulers with status info. |
| `POST` | `/api/notification/schedulers` | Create a scheduler. |
| `GET` | `/api/notification/schedulers/{id}` | Get a single scheduler. |
| `PUT` | `/api/notification/schedulers/{id}` | Modify a scheduler (partial). |
| `DELETE` | `/api/notification/schedulers/{id}` | Delete a scheduler. |
| `POST` | `/api/notification/schedulers/{id}/trigger` | Collect + push immediately (test run). |
| `GET` | `/api/notification/metrics/preview?include_users=true&include_online=false&include_online_keys=false` | Preview the exact JSON payload. |
| `GET` | `/api/notification/metrics/online?include_keys=false` | The [`online` block](#the-online-block) alone, for pull-based monitoring. |

### Create

```bash
curl -X POST https://your-panel/api/notification/schedulers \
  -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "name": "Prometheus collector",
    "webhook_url": "https://monitoring.example.com/marzban/push",
    "secret_key": "super-secret-token",
    "interval": 60,
    "is_enabled": true,
    "include_users": true
  }'
```

### List (with statuses)

```bash
curl https://your-panel/api/notification/schedulers \
  -H "Authorization: Bearer $TOKEN"
```

Each item includes runtime status: `last_run_at`, `last_status`
(`success`/`failed`/`pending`), `last_status_code`, `last_error`, `total_runs`,
`failed_runs`.

### Update (e.g. change interval / disable)

```bash
curl -X PUT https://your-panel/api/notification/schedulers/1 \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"interval": 30, "is_enabled": false}'
```

To clear the secret key, pass `"secret_key": null`.

### Online monitoring scheduler

```bash
curl -X POST https://your-panel/api/notification/schedulers \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{
    "name": "master online",
    "webhook_url": "https://master.example.com/push",
    "secret_key": "super-secret-token",
    "interval": 60,
    "include_users": false,
    "include_online": true,
    "include_online_keys": true,
    "online_interval": 600
  }'
```

An existing scheduler gets the block with
`PUT .../schedulers/{id}` and `{"include_online": true}`. Requests without the
three online fields keep working: on create they default to "off", on update
they leave the stored values alone.

### Online block without a push

```bash
curl "https://your-panel/api/notification/metrics/online?include_keys=true" \
  -H "Authorization: Bearer $TOKEN"
```

Returns the same object as the push `online` field. It shares the
`PUSH_METRICS_CACHE_TTL` cache with the schedulers; `measured_at` tells when it
was computed.

### Delete

```bash
curl -X DELETE https://your-panel/api/notification/schedulers/1 \
  -H "Authorization: Bearer $TOKEN"
```

### Test run now

```bash
curl -X POST https://your-panel/api/notification/schedulers/1/trigger \
  -H "Authorization: Bearer $TOKEN"
# -> {"success": true, "status_code": 200, "error": null}
```

---

## Managing schedulers via marzban-cli

Everything available in the API is also available in the CLI:

```bash
marzban cli notification list
marzban cli notification show <id>
marzban cli notification create --name "Prom" --webhook-url "https://.../push" \
    --interval 60 --secret "super-secret-token" --include-users --enabled
marzban cli notification update <id> --interval 30 --disabled
marzban cli notification update <id> --include-online --online-keys --online-interval 600
marzban cli notification enable <id>
marzban cli notification disable <id>
marzban cli notification send-now <id>     # test push immediately
marzban cli notification delete <id> -y
marzban cli notification online --keys     # print the online block
```

`create` takes the same `--include-online/--no-include-online`,
`--online-keys/--no-online-keys` and `--online-interval` options.

(When running directly: `marzban-cli.py notification ...`)

---

## Managing schedulers via the dashboard

Open the dashboard, click the **menu (☰)** in the header and choose
**"Notification Settings"** (visible to sudo admins). There you can:

- See every scheduler, its interval and live status badge.
- Add a new scheduler.
- Edit name / URL / secret / interval and toggle *Include users* and *Enabled*.
- Toggle *Include online* and *Online keys list*; the online block interval
  field appears when the block is on.
- **Send now** to test a webhook.
- Delete a scheduler.

The UI follows the existing dashboard styling (Chakra UI, light/dark, i18n).

---

## The push payload

Each push is a single JSON object sent via `POST` with
`Content-Type: application/json`.

```jsonc
{
  "schema_version": "1.0",
  "timestamp": 1750000000.123,        // unix seconds
  "collected_in_ms": 4.21,            // how long collection took
  "instance": "my-server-hostname",
  "scheduler_id": 1,
  "scheduler_name": "Prometheus collector",

  "server": {
    "hostname": "my-server-hostname",
    "cpu_cores": 4,
    "cpu_usage_percent": 12.5,
    "mem_total": 8273043456,
    "mem_used": 3123456789,
    "mem_free": 5149586667,
    "mem_usage_percent": 37.75,
    "disk_total": 84301250560,
    "disk_used": 25600000000,
    "disk_free": 58701250560,
    "disk_usage_percent": 30.4,
    "load_avg_1m": 0.42,
    "load_avg_5m": 0.39,
    "load_avg_15m": 0.35,
    "uptime_seconds": 864000,
    "incoming_bandwidth_speed": 152340,   // bytes/sec (realtime)
    "outgoing_bandwidth_speed": 98230
  },

  "marzban": {
    "version": "0.8.6",
    "total_users": 1250,
    "users_active": 1100,
    "users_disabled": 50,
    "users_expired": 70,
    "users_limited": 25,
    "users_on_hold": 5,
    "online_users": 312,
    "total_incoming_traffic": 9876543210,  // bytes (cumulative uplink)
    "total_outgoing_traffic": 1234567890,  // bytes (cumulative downlink)
    "total_traffic": 11111111100,
    "nodes_total": 3,
    "nodes_connected": 3
  },

  // Prometheus-ready flat samples (name/type/help/value/labels).
  "prometheus": [
    { "name": "marzban_up", "type": "gauge", "help": "...", "value": 1, "labels": {} },
    { "name": "marzban_users_total", "type": "gauge", "help": "...", "value": 1250, "labels": {} },
    { "name": "marzban_users", "type": "gauge", "help": "...", "value": 1100, "labels": { "status": "active" } },
    { "name": "marzban_online_users", "type": "gauge", "help": "...", "value": 312, "labels": {} },
    { "name": "marzban_cpu_usage_percent", "type": "gauge", "help": "...", "value": 12.5, "labels": {} }
    // ... ~28 samples total
  ],

  // Present only when include_users = true.
  "users": [
    {
      "username": "john",
      "status": "active",
      "used_traffic": 5368709120,
      "lifetime_used_traffic": 10737418240,
      "data_limit": 53687091200,
      "data_limit_reset_strategy": "no_reset",
      "expire": 1760000000,
      "online_at": "2026-06-20T12:34:56",
      "created_at": "2026-01-01T00:00:00",
      "admin": "superadmin"
    }
  ],

  // Present only when the scheduler has include_online, once per
  // online_interval. Without it the key is absent (not null).
  "online": {
    "measured_at": 1750000000,
    "window_seconds": 1200,
    "tz": "Europe/Moscow",
    "day": "2026-06-15",
    "collected_in_ms": 3.1,
    "keys_online": 3,
    "users_online": 2,
    "keys_unique_today": 940,
    "users_unique_today": 610,
    "keys_new_today": 12,
    // only with include_online_keys
    "keys": { "371103580": 15, "371103580S2": 240, "BLACK_988380001S1": 1130 }
  }
}
```

`marzban.online_users` is unrelated to the block and unchanged: keys with
traffic (`online_at`) in the last 24 hours, any status.

### Why two metric representations?

- The nested `server` / `marzban` objects are convenient for general-purpose
  consumers, dashboards, n8n flows, Grafana Infinity, etc.
- The `prometheus` array maps 1:1 to Prometheus samples. Your receiver can turn
  it into the Prometheus text exposition format trivially (or feed it to a
  Pushgateway / remote-write proxy). The same metric set is also available via
  the pull-based [`/api/metrics`](#prometheus-scrape-endpoint) endpoint.

---

## The online block

Online keys and users of the panel, counted by the rules of the 10-minute
monitor that used to read the panels' databases directly. The rules are kept as
that monitor had them, quirks included, so the new series continues the old
one.

### Compatibility

The block is opt-in per scheduler (`include_online`, off by default; the
migration turns it off for existing schedulers). A push without the block is
byte-for-byte the payload sent before the feature: the `online` key is absent,
not `null`, and `schema_version` stays `"1.0"`. A receiver that ignores
unknown top-level keys needs no change to keep working; one that wants the
online monitoring reads `payload.get("online")`.

### When the block is sent

- Time is cut into `online_interval`-second slots counted from the Unix epoch
  (`slot = floor(now / online_interval)`). The block rides on the **first
  successful push of each slot** and is left out of the other pushes. All
  panels with the same `online_interval` report within one push `interval`
  after the slot boundary, so sums across panels describe the same moment, as
  one run of the old monitor did. With `online_interval` ≤ `interval` every
  push carries it.
- A push that fails (non-2xx, timeout) does not use up the slot: the next push
  carries a fresh block. Any 2xx counts as delivered — a receiver that answers
  `204` to an oversized body without reading it loses that slot's block.
- *Send now* (`/trigger`, `send-now`) always attaches the block when the
  scheduler has it enabled and does not touch the slot tracking. After a panel
  restart the first push carries a block too. A receiver may therefore get two
  blocks in one slot: bucket by `measured_at // online_interval` and keep the
  last one.
- A computed block is cached for `PUSH_METRICS_CACHE_TTL` seconds and shared by
  the schedulers and `GET /api/notification/metrics/online`; `measured_at` is
  when it was computed, not when it was sent.

### Fields

| Field | Meaning | Old monitor (Marzban part, one panel) |
|---|---|---|
| `measured_at` | Unix seconds of the measurement. | run time (`online_static.time`; here real Unix time, not the MSK-shifted `due_date`) |
| `window_seconds` | `PUSH_ONLINE_WINDOW`: activity this recent makes a key online. | the 20-minute threshold |
| `tz`, `day` | Time zone and date (`YYYY-MM-DD`) of the "today" counters. | Moscow day |
| `collected_in_ms` | Time spent computing the block. | — |
| `keys_online` | Keys that are connected and active within the window. | `keys_online_static.marz_keys_online` |
| `users_online` | Distinct users among the online keys. | `online_static.marz_online` |
| `keys_unique_today` | Keys whose latest activity falls on `day`. | `daily_keys_statistics.daily_marzban_unique_keys` |
| `users_unique_today` | Distinct users among them. | `daily_statistics.daily_marzban_unique` |
| `keys_new_today` | Keys created on this panel on `day`. | `daily_keys_statistics.new_marzban_keys` |
| `keys` | Only with `include_online_keys`: online key name → seconds since its last activity, freshest first. Capped at `PUSH_ONLINE_KEYS_LIMIT`; a map shorter than `keys_online` was cut, the counters are always complete. | `connected_keys` rows with `status = connected`, `compound = online` |

### Rules

- **Watched keys**: status `active`, `on_hold` or `limited`. Keys in other
  statuses are never online.
- **Last activity** = the latest of `online_at`, `last_status_change` and
  `edit_at`. An edit or a status change in the panel (extension, new limit,
  re-enable) counts as activity: the key stays online for the window even
  without traffic. A newly created key is active from its creation, because
  Marzban stamps `last_status_change` then.
- **Connected**:
  - a key whose subscription was ever revoked (`sub_revoked_at` is set) is
    never connected, whatever its status;
  - `limited`: connected unless it has both a data limit and traffic and the
    traffic reached the limit;
  - `on_hold`: connected unless `on_hold_timeout` has passed;
  - `active`: not connected if `expire` has passed or the traffic reached the
    data limit.
- **Online** = watched, connected, and last activity not older than
  `window_seconds`.
- **User** = the key name without the leading `BLACK_` and the trailing
  `S<digits>` of an extra cabinet: `371103580S2`, `BLACK_371103580S2` and
  `371103580` are one user. `!2` is not stripped.
- **Today** = `[00:00, 24:00)` in `PUSH_ONLINE_TIMEZONE`.
- **Unique today**: traffic today (`online_at`) in any status, or an edit or a
  status change today of a watched key. The old monitor counted keys whose last
  activity it had seen today, and it saw a key only while it was watched:
  traffic happens only then, while edits and status changes of disabled or
  expired keys (the expiry itself, for one) never reached it.
- **New today**: `created_at` today.

### What the receiver has to do itself

The old monitor saw all panels at once; a panel sees only itself.

1. **Totals across panels** are sums of the per-panel counters of one slot.
   They count a user with keys on two panels twice (the old monitor counted
   such a user once), and likewise a key name present on two panels (it took
   the record with the latest activity). Exact numbers need the `keys` map:
   union of `base_user_id(key)` over the panels' maps of the slot.
2. **No check against the service's user table** (`trasty.users` in the old
   monitor): test and service keys are counted. Filter by the `keys` map if
   needed.
3. **Daily maxima** of online keys/users: the maximum of the slot totals over
   the day, kept by the receiver.
4. **Unique users today across panels**: the sum of `users_unique_today`
   counts multi-panel users more than once. The union of the users from the
   `keys` maps over the day covers every user who was connected while active
   (`online_interval` ≤ `window_seconds` makes every moment of activity fall
   into some slot's window); users active only while disconnected are missed.
5. **"New"** is "created on this panel today", not "seen by the monitoring for
   the first time": a key recreated on another panel is new there. New
   *users* are not reported; take them from the service's own registrations.
6. **No block in a slot means no data**, not zero — the same as an unread
   panel in the old monitor.
7. **Deleted keys** drop out of today's counters at once; the old monitor
   remembered them till the end of the day.
8. **AmneziaWG** is not part of the block: it covers Marzban keys only.

### Size

| Content | Body size |
|---|---|
| Counters | ≈ 250 bytes per block |
| `keys` map | ≈ 25–30 bytes per key; ≈ 85 KB at the default cap of 3000 |

A push with a large `users` array may already be close to a receiver's body
limit (e.g. 256 KB). Send the `keys` map from a scheduler with `include_users`
off.

### Receiver sketch

Keeps a few integers per panel; the key maps of a slot live only while it is
aggregated.

```python
import re
from collections import defaultdict

SLOT = 600                      # the schedulers' online_interval
COUNTERS = ("keys_online", "users_online", "keys_unique_today",
            "users_unique_today", "keys_new_today")
EXTRA_CABINET = re.compile(r"^(.+?)S\d*$")

latest = {}                     # panel -> (slot, counters)
slot_users = defaultdict(set)   # slot -> users online on any panel


def base_user_id(key: str) -> str:
    if key.startswith("BLACK_"):
        key = key[len("BLACK_"):]
    m = EXTRA_CABINET.match(key)
    return m.group(1) if m else key


def on_push(panel: str, payload: dict) -> None:
    block = payload.get("online")
    if block is None:           # older panel or scheduler without the block
        return
    slot = block["measured_at"] // SLOT
    latest[panel] = (slot, {k: block[k] for k in COUNTERS})
    if "keys" in block:
        slot_users[slot].update(base_user_id(k) for k in block["keys"])


def totals(slot: int) -> dict:
    rows = [c for s, c in latest.values() if s == slot]
    result = {k: sum(r[k] for r in rows) for k in COUNTERS}
    result["panels"] = len(rows)
    if slot in slot_users:      # exact cross-panel online users
        result["users_online_dedup"] = len(slot_users.pop(slot))
    return result
```

---

## Verifying the request (secret key + HMAC)

When a scheduler has a `secret_key`, two headers are added to every request:

| Header | Value |
|---|---|
| `X-Webhook-Secret` | The raw secret key (simple shared-secret check). |
| `X-Signature-256` | `sha256=<hex>` HMAC-SHA256 of the **raw request body** keyed by the secret. |

Always verify against the **raw bytes** of the body (before JSON parsing).

### Python (FastAPI) verification

```python
import hmac, hashlib
from fastapi import FastAPI, Request, HTTPException

SECRET = b"super-secret-token"
app = FastAPI()

@app.post("/marzban/push")
async def receive(request: Request):
    raw = await request.body()

    # Option A: shared secret
    if request.headers.get("x-webhook-secret") != SECRET.decode():
        raise HTTPException(401, "bad secret")

    # Option B: HMAC signature (recommended)
    expected = "sha256=" + hmac.new(SECRET, raw, hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, request.headers.get("x-signature-256", "")):
        raise HTTPException(401, "bad signature")

    payload = await request.json()
    # ... handle payload["server"], payload["marzban"], payload["users"] ...
    return {"ok": True}
```

### Node.js (Express) verification

```js
const express = require("express");
const crypto = require("crypto");

const SECRET = "super-secret-token";
const app = express();

// keep the raw body for signature verification
app.use(express.json({ verify: (req, _res, buf) => { req.rawBody = buf; } }));

app.post("/marzban/push", (req, res) => {
  const expected =
    "sha256=" + crypto.createHmac("sha256", SECRET).update(req.rawBody).digest("hex");
  const got = req.headers["x-signature-256"] || "";
  if (
    expected.length !== got.length ||
    !crypto.timingSafeEqual(Buffer.from(expected), Buffer.from(got))
  ) {
    return res.status(401).json({ error: "bad signature" });
  }
  const payload = req.body;
  // ... handle payload ...
  res.json({ ok: true });
});

app.listen(8799);
```

A response with any 2xx status code is treated as success.

---

## Building a receiver API

### Example: push → Prometheus exposition (Flask + Pushgateway-like)

```python
from flask import Flask, request, Response

app = Flask(__name__)
latest = {"text": ""}

@app.post("/marzban/push")
def push():
    payload = request.get_json()
    lines, seen = [], set()
    for s in payload.get("prometheus", []):
        if s["name"] not in seen:
            if s.get("help"):
                lines.append(f"# HELP {s['name']} {s['help']}")
            lines.append(f"# TYPE {s['name']} {s['type']}")
            seen.add(s["name"])
        if s.get("labels"):
            lbl = ",".join(f'{k}="{v}"' for k, v in s["labels"].items())
            lines.append(f"{s['name']}{{{lbl}}} {s['value']}")
        else:
            lines.append(f"{s['name']} {s['value']}")
    latest["text"] = "\n".join(lines) + "\n"
    return {"ok": True}

# Point a Prometheus scrape job at this:
@app.get("/metrics")
def metrics():
    return Response(latest["text"], mimetype="text/plain")
```

### Example Grafana setup

- Use the Flask receiver above and scrape its `/metrics` with Prometheus, then
  build Grafana dashboards on `marzban_*` series (e.g. `marzban_online_users`,
  `marzban_users{status="active"}`, `rate(marzban_traffic_bytes_total[5m])`).
- Or push the raw JSON into a store that Grafana can query (Loki/Infinity/ES).

---

## Prometheus scrape endpoint

In addition to push, the same metric set is exposed in the Prometheus text
exposition format (pull model) at:

```
GET /api/metrics        (requires admin bearer token; users array not included)
```

Example Prometheus scrape config:

```yaml
scrape_configs:
  - job_name: marzban
    scheme: https
    metrics_path: /api/metrics
    authorization:
      type: Bearer
      credentials: "YOUR_ADMIN_TOKEN"
    static_configs:
      - targets: ["your-panel:443"]
```

---

## Configuration

These optional environment variables tune the feature (sensible defaults shown):

| Variable | Default | Description |
|---|---|---|
| `PUSH_SCHEDULER_MIN_INTERVAL` | `5` | Minimum allowed scheduler interval (seconds). |
| `JOB_SYNC_PUSH_SCHEDULERS_INTERVAL` | `15` | How often live jobs are reconciled with the DB. |
| `PUSH_METRICS_CACHE_TTL` | `2` | Seconds a metrics snapshot is reused across schedulers. |
| `PUSH_WEBHOOK_TIMEOUT` | `15` | HTTP timeout (seconds) per webhook delivery. |
| `PUSH_ONLINE_WINDOW` | `1200` | Online block: a key is online if its last activity is not older than this (seconds). |
| `PUSH_ONLINE_TIMEZONE` | `Europe/Moscow` | Online block: the calendar day of the "today" counters (IANA name; an unknown name falls back to UTC with an error in the log). |
| `PUSH_ONLINE_KEYS_LIMIT` | `3000` | Online block: ceiling on the `keys` map. |

The schedulers themselves are stored in the database (`notification_schedulers`
table, added by Alembic migration `f1a2b3c4d5e6`; the online block options by
`f6a7b8c9d0e1`) and managed at runtime — no env configuration is required to
use the feature.
