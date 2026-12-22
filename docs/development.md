# Development

## Layout

A Swift package with no dependencies beyond macOS.

| Path | Role |
|---|---|
| `Sources/WeightRoomCore/` | Everything except the user interface. |
| `… Memory.swift`, `Evaluation.swift` | Memory statistics, per-app memory, status rules, model fit. |
| `… Changes.swift`, `Analysis.swift` | What changed between checks and what justifies asking Claude; Claude's verdict and the rule-based one. |
| `… LocalModels.swift` | Finding running local models. |
| `… Settings.swift`, `Usage.swift`, `Keychain.swift`, `LoginItem.swift` | Settings and Claude prices, usage ledger and cost estimates, API key, start at login. |
| `… Claude.swift`, `Prompt.swift` | The two Claude connections and the system prompt. |
| `… Monitor.swift` | The sampling loop, the decision to ask, the checks and their history. |
| `… HTTPServer.swift`, `API.swift` | The local server and its endpoints. |
| `Sources/weightroom/` | The program: command line, menu bar item (AppKit) and window (WebKit). |
| `index.html` | The whole dashboard (Dashboard and Setup) as one page with inline CSS and JavaScript. |
| `install.sh` | Builds `WeightRoom.app`. |
| `Tests/WeightRoomCoreTests/` | Unit tests. |
| `docs/` | Documentation. |
| `docs/images/` | The app icon (`app-icon.svg`, and `WeightRoom.icns` for the app) and the README banner (`hero.svg`) and badges. Their text is drawn as shapes, so a new Swift version or licence needs a new image. |

## Running from source

```bash
swift run weightroom menubar        # menu bar app with logs in the terminal
swift run weightroom --no-open      # core and server only
swift run weightroom --once         # one sample as JSON
```

Use a throwaway data folder so experiments do not touch your history:

```bash
WEIGHTROOM_DATA_DIR=/tmp/wr-dev swift run weightroom --no-open --port 8799
```

## Tests

```bash
swift test
```

The tests cover the memory arithmetic, status classification, the fit formula, snapshot differences, parsing and cleaning of Claude's replies, local-model detection, the gating rules, settings validation, cost estimates, API-key format checks, quiet hours and the local server. They need no network and no Claude. They use Swift Testing, which comes with the Command Line Tools, and need Swift 6.1 or later.

`golden.json` holds inputs and results recorded from the original Python version of weightroom, up to commit `3e60e9d`. When you change a rule or a text on purpose, update the affected entries.

To exercise the gating end to end without spending anything, point the API backend at a local stub:

```bash
WEIGHTROOM_BACKEND=api WEIGHTROOM_API_URL=http://127.0.0.1:9000/v1/messages ANTHROPIC_API_KEY=sk-ant-test-key-for-local-stub-0000 swift run weightroom --no-open
```

## Updating prices or models

Edit `ClaudeModel.all` in `Settings.swift` (id, label, input and output price per million tokens, note). The cost table, the model picker and settings validation all derive from it. Update `docs/costs.md` to match.

## Adding a local-model runner

- A **process** runner: add its executable name to `llamaPrograms` in `LocalModels.swift`, or for a Python program add a `(text-in-arguments, label)` pair to `pythonRunners`.
- A runner with a **local HTTP API**: read it next to Ollama and LM Studio in `LocalModels.fromLocalAPIs`, returning a `RunningModel`, and add a test.

Keep the privacy rule: command lines may be read locally to find a model name, but must never be added to what is sent to Claude.

## Conventions

- System tools are called by absolute path (`/bin/ps`, `/usr/sbin/lsof`, `/usr/bin/security`) because apps started from the Finder have a minimal `PATH`.
- Anything shown to Claude is built in `Monitor.context` in `Monitor.swift`; review it when adding data.
- The server must stay on `127.0.0.1` with the Host and `X-WeightRoom` checks.
- Keep it advisory: no code path should kill a process or change system settings.
