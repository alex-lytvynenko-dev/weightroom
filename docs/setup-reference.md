# Setup reference

Open **Setup** in the window (or **Settings…** in the menu bar item). Changes save automatically and apply immediately.

## Settings

### Claude connection

| Setting | Key | Values | Default |
|---|---|---|---|
| Connection | `backend` | `cli` (Claude subscription through the `claude` command), `api` (Anthropic API key) | `cli` if the `claude` command is found, otherwise `api` when a key is saved |
| Model for regular (automatic) checks | `model_auto` | `claude-haiku-5-5`, `claude-sonnet-5-5`, `claude-opus-5-5`, `claude-fable-5-2` | `claude-haiku-5-5` |
| Model for Check now | `model_manual` | same list | `claude-sonnet-5-5` |
| Hand complicated cases to the Check now model | `escalate_auto` | `true`, `false` | `true` |

Automatic checks read a short snapshot that weightroom has already measured and compared, so the cheapest model is usually enough. Check now is what you press before loading a model, when the advice matters most, so it uses a stronger model.

With `escalate_auto` on, the regular model marks a case as complicated when it sees real trade-offs (unloading a running model vs suspending the VM vs a smaller quant), a planned model that only just fits or exceeds the GPU limit, contradictory signals, or an unclear cause. The Check now model then analyses the same snapshot again and its answer is shown, with a note saying the case was handed over. A hand-over is one extra request: on the API it adds that model's per-check price, and it is skipped once the monthly cap is reached. It never happens when both models are the same or `WEIGHTROOM_MODEL` is set.

The API key is not a setting: it lives in the macOS Keychain and is managed by **Save key**, **Test key** and **Remove key**.

### Sensitivity and limits

| Setting | Key | Range | Default | Meaning |
|---|---|---|---|---|
| Sensitivity | `sensitivity` | `calm`, `normal`, `eager` | `normal` | How large a worsening must be before Claude is asked. See the table in [How it works](how-it-works.md#when-claude-is-asked). |
| Minimum gap | `min_gap_minutes` | 1–240 | 5 | Minimum time between automatic checks. While the status is red the gap is a fixed 2 minutes instead. |
| Daily limit | `daily_limit` | 1–500 | 20 | Maximum automatic checks per day. Manual checks do not count against it. |
| Monthly cap | `monthly_cap_usd` | 0–10000 | 5 | API connection only. Automatic checks stop at this spend; 0 means no cap. Manual checks ask for confirmation. |

### Apps to watch

`watched_apps` (default: Claude, Cursor, Google Chrome, Warp, WhatsApp, Parallels Desktop; up to 30 names). Watched apps are always listed in the dashboard and are included in change detection even when small. Other apps appear when they are among the largest. Names are matched against the application name, helper processes included.

### Model planning

| Setting | Key | Range | Default | Meaning |
|---|---|---|---|---|
| Overhead | `overhead_gb` | 0–64 | 2 | Allowance for KV cache and activations added to the weights when judging fit. Increase for long contexts. |
| GPU memory limit | `gpu_limit_gb` | 1–512, or empty | empty | Empty uses the macOS default (about 2/3 of RAM up to 36 GB, 3/4 above) or the value of `iogpu.wired_limit_mb` if you set it. Set a number if you have raised the limit. weightroom never changes it. |
| Usual models | `usual_models` | up to 20 entries of name and size (0.1–512 GB) | none | Shown as one-click buttons in the planner. |

### Notifications

| Setting | Key | Values | Default |
|---|---|---|---|
| Notify when | `notify_level` | `off`, `act_now`, `caution` | `caution` |
| Quiet hours | `quiet_start`, `quiet_end` | `HH:MM`, or empty | empty |

Notifications are sent only for automatic checks whose level worsens. Quiet hours may span midnight (for example 22:30 to 07:00).

### System

| Setting | Key | Values | Default |
|---|---|---|---|
| Menu bar item | `menubar_style` | `dot` (coloured dot only), `gb` (dot and free memory) | `dot` |
| Start at login | n/a | on/off | off |

Start at login writes `~/Library/LaunchAgents/local.weightroom.plist`. A change of menu bar style applies within a few seconds.

### Privacy

**Clear history** deletes the saved checks. The usage ledger is kept so the cost estimate stays accurate.

## Command-line flags

`swift run -c release weightroom [flags]`, or `WeightRoom.app/Contents/MacOS/weightroom [flags]`, starts the dashboard server and monitor without the menu bar item.

| Flag | Default | Meaning |
|---|---|---|
| `--port N` | 8765 | Port for the local server (always bound to `127.0.0.1`). |
| `--interval S` | 10 | Seconds between local samples. |
| `--min-gap-minutes N` | from Setup | Override the minimum gap for this run. |
| `--daily-limit N` | from Setup | Override the daily limit for this run. |
| `--model-gb N` | 0 | Weights size of a model you plan to load. |
| `--overhead-gb N` | from Setup | Override the overhead for this run. |
| `--no-notify` | off | Disable macOS notifications. |
| `--no-open` | off | Do not open a browser tab. |
| `--once` | off | Print one sample as JSON and exit. |

`weightroom menubar` starts the menu bar app and `weightroom window` opens the dashboard window; WeightRoom.app does both.

## Environment variables

| Variable | Meaning |
|---|---|
| `WEIGHTROOM_BACKEND` | `cli` or `api`; overrides the Setup choice. |
| `WEIGHTROOM_MODEL` | Claude model id; overrides both Setup models and turns off hand-over. |
| `WEIGHTROOM_DATA_DIR` | Where settings and history are stored. |
| `WEIGHTROOM_API_URL` | Alternative Messages API URL (for a proxy or a test double). |
| `ANTHROPIC_API_KEY` | Used as the API key only if the Keychain has none. It is removed from the environment of the `claude` command so the subscription is used. |

Variables can also be put in `.env` in the project folder or in `~/.config/weightroom/env` (`NAME=value` lines). See `.env.example`.

## Files

| Path | Contents |
|---|---|
| `~/Library/Application Support/weightroom/settings.json` | Your settings. |
| `~/Library/Application Support/weightroom/checks.jsonl` | One line per Claude check: time, trigger, analysis, snapshot. The last 50 are loaded at start. |
| `~/Library/Application Support/weightroom/usage.jsonl` | One line per check: time, model, connection, token counts and cost. Used for estimates and the cap. No content. |
| `~/Library/Logs/weightroom.log` | Output of the menu bar app when started from WeightRoom.app or at login. |
| `~/Library/LaunchAgents/local.weightroom.plist` | Present only while Start at login is on. |
| Keychain item `weightroom` / `anthropic-api-key` | The API key, if you saved one. |
| `~/Desktop/WeightRoom.app` | The app built by `install.sh`. |
