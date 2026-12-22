# Development

## Layout

| File | Role |
|---|---|
| `weightroom.py` | The core, standard library only: system sampling, status rules, model fit, local-model detection, change tracking, settings, Keychain, cost estimates, the Claude backends, the monitor thread and the HTTP server. Also runnable on its own as the browser version. |
| `index.html` | The whole UI (Dashboard and Setup) as one page with inline CSS and JavaScript, served by `weightroom.py`. |
| `menubar.py` | The menu bar app (`rumps`). Starts the monitor and the server in threads and shows the status item. |
| `window.py` | A native window (`pywebview`, WebKit) showing the dashboard. A separate process. |
| `install.sh` | Creates `.venv` and `WeightRoom.app`. |
| `tests/test_weightroom.py` | Unit tests. |
| `docs/` | Documentation. |
| `docs/images/` | The app icon (`app-icon.svg`, and `WeightRoom.icns` for the launcher) and the README banner (`hero.svg`) and badges. Their text is drawn as shapes, so a new Python version or licence needs a new image. |

Only `menubar.py` and `window.py` need third-party packages; `weightroom.py` does not.

## Running from source

```bash
./install.sh                        # one-time: creates .venv and the launcher
.venv/bin/python menubar.py         # menu bar app with logs in the terminal
python3 weightroom.py --no-open     # core and server only
python3 weightroom.py --once        # one sample as JSON
```

Use a throwaway data folder so tests and experiments do not touch your history:

```bash
WEIGHTROOM_DATA_DIR=/tmp/wr-dev python3 weightroom.py --no-open --port 8799
```

## Tests

```bash
python3 -I -m unittest discover -s tests
```

The tests cover parsing of `vm_stat`, swap and `ps` output, status classification, the fit formula, snapshot differences, parsing and cleaning of Claude's JSON, local-model detection, the gating rules, settings validation, cost estimates, API-key format checks and the sensitivity presets. They need no network, no Claude and no macOS tools.

To exercise the gating end to end without spending anything, point the API backend at a local stub:

```bash
WEIGHTROOM_BACKEND=api WEIGHTROOM_API_URL=http://127.0.0.1:9000/v1/messages ANTHROPIC_API_KEY=sk-ant-test-key-for-local-stub-0000 python3 weightroom.py --no-open
```

## Updating prices or models

Edit the `MODELS` list near the top of the settings block in `weightroom.py` (id, label, input and output price per million tokens, note). The cost table, the model picker and settings validation all derive from it. Update `docs/costs.md` to match.

## Adding a local-model runner

- A **process** runner: add its executable name to `LLAMA_EXES`, or for a Python program add a `(text-in-arguments, label)` pair to `PY_RUNNERS`.
- A runner with a **local HTTP API**: add a function next to the Ollama and LM Studio readers in `runtime_api_models` that returns the same fields (name, runner, weights size) and add a test.

Keep the privacy rule: command lines may be read locally to find a model name, but must never be added to what is sent to Claude.

## Conventions

- Memory tools are called by absolute path (`/usr/sbin/sysctl`, `/usr/bin/vm_stat`, `/bin/ps`) because apps started from the Finder have a minimal `PATH`.
- Anything shown to Claude is built in `Monitor.context`; review it when adding data.
- The server must stay on `127.0.0.1` with the Host and `X-WeightRoom` checks.
- Keep it advisory: no code path should kill a process or change system settings.
