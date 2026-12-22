# HTTP API

The window and the menu bar item use a small JSON API on `http://127.0.0.1:8765` (change the port with `--port`). It is meant for weightroom's own pages, but you can script against it, for example to show the status in another tool. It is not a stable public interface and may change between versions.

## Rules

- Local only: the server binds to `127.0.0.1`.
- Every request needs a `Host` header of `127.0.0.1:<port>` or `localhost:<port>` (curl and browsers send this automatically). Anything else returns `403 {"error": "bad host"}`.
- Every `POST` needs the header `X-WeightRoom: 1` and a JSON body. Without it the response is `403 {"error": "missing header"}`.
- Query strings are ignored.
- Errors are JSON with an `error` message and a 4xx status.

## Endpoints

### `GET /`
The dashboard page.

### `GET /api/state`
Everything the dashboard shows, in one object. Top-level fields:

| Field | Contents |
|---|---|
| `now` | Latest memory sample: `status` (`green`, `amber`, `red`), `reasons`, `total_gb`, `used_gb`, `app_gb`, `wired_gb`, `compressed_gb`, `cache_gb`, `avail_gb`, `swap_used_gb`, `swap_total_gb`, `swapout_mbs`, `swapin_mbs`, `pressure`. |
| `history` | Recent samples for the charts (up to 2 hours at the default interval). |
| `groups` | Applications with resident memory, change since the last check, and flags for watched apps and LLM-looking processes. |
| `vms` | Parallels virtual machines: name, state and assigned RAM. |
| `models` | Detected local models: runner, name, weights size, memory. |
| `model_gb`, `fit` | The planned model size and its fit verdict. |
| `chip`, `interval` | Chip name and sampling interval in seconds. |
| `ai` | Claude connection: `available`, `backend`, `model`, `model_label`. |
| `latest`, `timeline` | The latest check (trigger, usage, snapshot, delta, `analysis`, error if any) and a short history of earlier checks. |
| `running_since`, `waiting`, `live_delta` | A check in progress; what weightroom is waiting for before the next automatic check; the live difference since the last check. |
| `usage` | `auto_today`, `manual_today`, `daily_limit`, `min_gap_minutes`, `month_spend`, `monthly_cap`. |

Treat unknown fields as additions.

Example: print the current status and available memory.

```bash
curl -s http://127.0.0.1:8765/api/state | python3 -c "import sys,json; n=json.load(sys.stdin)['now']; print(n['status'], n['avail_gb'], 'GB available')"
```

### `GET /api/settings`
Current `settings`, the `models` list with prices, the `estimates` cost table, `stats` from your usage ledger, `key_hint` (a masked hint, never the key), whether the `claude` command was found (`cli_found`), the active `backend`, `login_item`, `data_dir` and the default GPU limit.

### `POST /api/model`
Set the planned model size.

```bash
curl -s -X POST -H 'X-WeightRoom: 1' http://127.0.0.1:8765/api/model -d '{"gb": 16}'
```

Body `{"gb": number}` (0 clears it, maximum 512). Returns `{"ok": true, "fit": {...}, "model_gb": 16}`. `fit` has `verdict`, `need_gb`, `headroom_gb`, `free_up_gb` and `gpu_limit_gb`, or is `null` when no model is set.

### `POST /api/check`
Start a Claude check now. Body `{}` or `{"force": true}`. Returns `{"started": bool, "running_since": time}`. If the monthly cap is reached and `force` is not set, it returns `{"started": false, "blocked": "<reason>"}`.

### `POST /api/settings`
Change one or more settings, for example `{"sensitivity": "calm", "daily_limit": 10}`. Keys and ranges are listed in the [Setup reference](setup-reference.md#settings). Returns `{"ok": true}`, or `400 {"ok": false, "error": "..."}` and no change on invalid values.

### `POST /api/key`
Save or remove the API key. Body `{"key": "sk-ant-..."}` to save (the format is checked) or `{"clear": true}` to remove. Returns `{"ok": true, "key_hint": "..."}`. The key is passed to the Keychain and never returned.

### `POST /api/key/test`
Make one tiny request to verify the saved key. Returns `{"ok": true, ...}`, or `{"ok": false, "error": "..."}` (for example when no key is saved).

### `POST /api/clear-history`
Delete the saved checks. Returns `{"ok": true}`.

### `POST /api/login-item`
Turn start at login on or off. Body `{"enabled": true}` or `{"enabled": false}`. Returns `{"ok": true, "login_item": bool}`.

### `POST /api/quit`
Stop weightroom (the monitor, server and menu bar item).
