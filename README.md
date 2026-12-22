<p align="center">
  <img src="docs/images/hero.svg" alt="WeightRoom: a crane lowers a red weight towards a free place between the towers of an Art Deco skyline. Is there room for the weights? Memory advisor for local LLMs on macOS." width="100%">
</p>

<a href="#requirements"><img src="docs/images/badges/platform.svg" alt="Platform: macOS"></a>
<a href="LICENSE"><img src="docs/images/badges/license.svg" alt="License: Apache-2.0"></a>
<a href="#requirements"><img src="docs/images/badges/python.svg" alt="Python 3.12"></a>
<a href="docs/privacy-and-security.md#what-weightroom-does-not-do"><img src="docs/images/badges/system-access.svg" alt="System access: advisory only"></a>

# <img src="docs/images/app-icon.svg" alt="" width="48" align="absmiddle"> WeightRoom

**Is there room for the weights?** WeightRoom is a macOS menu bar app that watches your Mac's memory and tells you, in plain language, whether you can load a local LLM without pushing the machine into heavy swapping.

It is built for people who run local models (Unsloth, llama.cpp, MLX, Ollama, LM Studio, vLLM, PyTorch) on a Mac with unified memory, while a browser, an editor, chat apps and a virtual machine are also open.

- **Always-on, local, free monitoring.** Memory, swap, pressure and per-app usage are sampled every 10 seconds on your machine. No network, no cost.
- **Claude explains the situation, but only when it matters.** When something gets significantly worse, WeightRoom asks Claude for a short, ranked list of what to do, with the memory each step frees and copy-able commands. It compares every check with the previous one, so you see what got better or worse since last time.
- **Knows which models are running.** It detects llama.cpp, MLX, vLLM, Unsloth, Ollama, LM Studio, Jupyter and large Python processes, with model names and weight sizes.
- **Answers "will it fit?" before you load.** Enter a model size (or pick one of your usual models) and see whether it fits, how tight it is, and how much to free first.
- **Predictable cost.** Use your Claude subscription (no per-request charge) or an API key with a cost estimate, a model choice and a monthly spending cap.
- **Advisory only.** WeightRoom never quits apps, kills processes or changes system settings. It suggests; you decide.

## What you get

| Where | What |
|---|---|
| Menu bar | A coloured dot (🟢 🟡 🔴) for the current status. Click for Claude's headline and trend, the memory numbers, running models and the top next steps. |
| Details window | Claude's analysis, what changed, a numbered action list, running models, the model-fit planner, memory charts and the top memory users. |
| Setup tab | Claude connection (subscription or API key), model, cost estimate, sensitivity and limits, apps to watch, usual models, notifications, start at login, privacy. |

## Requirements

- A Mac running macOS (developed and tested on Apple Silicon; Intel is untested).
- Python 3 (developed and tested with 3.12; the system or Homebrew Python works).
- For Claude analysis, one of:
  - a Claude Pro/Max subscription with the [Claude Code](https://claude.com/claude-code) command-line tool (`claude`) installed and signed in, or
  - an Anthropic API key.

  Without either, WeightRoom still monitors memory and gives rule-based advice.
- Optional: Parallels Desktop (`prlctl`) so VM memory is included; Ollama or LM Studio running for model detection.

## Quick start

```bash
git clone https://github.com/alex-lytvynenko-dev/weightroom.git
cd weightroom
./install.sh
```

`install.sh` creates a private Python environment (installing `rumps` for the menu bar and `pywebview` for the window) and puts **WeightRoom.app** on your Desktop. Double-click it. A dot appears in the menu bar and the window opens.

If you only want the dashboard in a browser, with no extra packages:

```bash
python3 weightroom.py --model-gb 16        # opens http://127.0.0.1:8765
```

See [Getting started](docs/getting-started.md) for the first-run walk-through.

## How it decides when to call Claude

Sampling and change detection run locally. Claude is asked automatically only when something gets **worse** and stays that way for about 20 seconds: the status worsens, available memory drops 2 GB or more, swap grows, an app grows by 1 GB or more, a local model starts or stops, or a VM resumes. Automatic checks are at least 5 minutes apart (a fixed 2 minutes when the status is red) and capped per day. Improvements and quiet periods never trigger a request. You can always press **Check now**. Sensitivity and limits are configurable in Setup. Details: [How it works](docs/how-it-works.md).

## Documentation

| Document | Contents |
|---|---|
| [Getting started](docs/getting-started.md) | Install, first run, menu bar and window, start at login, uninstall |
| [How it works](docs/how-it-works.md) | Architecture, how memory is measured, status rules, model-fit formula, model detection, change tracking, the check lifecycle |
| [Setup reference](docs/setup-reference.md) | Every setting, its range and default, command-line flags, environment variables, files |
| [Costs](docs/costs.md) | Subscription versus API, price table, cost estimates, spending cap, how to spend less |
| [Privacy and security](docs/privacy-and-security.md) | Exactly what is sent to Claude, where data and the API key are stored, how the local server is protected |
| [HTTP API](docs/http-api.md) | The local JSON API that the window and menu bar use |
| [Troubleshooting](docs/troubleshooting.md) | Menu bar item not visible, Claude not answering, window problems, and more |
| [Development](docs/development.md) | Code layout, running tests, updating prices, adding a model runner |

## Limits to be aware of

- "Available memory" is an estimate: total memory minus app, wired and compressed memory, like Activity Monitor's *Memory Used*. File cache counts as reclaimable.
- Per-app figures are resident memory (RSS). On Apple Silicon, model weights are largely *wired* GPU memory and barely show up in a process's RSS, so WeightRoom reports the weights size separately when it can find it.
- The GPU memory limit shown is the macOS default (about two thirds of RAM up to 36 GB, three quarters above) unless you override it. WeightRoom does not change it.
- Claude's advice is only as good as the numbers it is given. It is guidance, not a guarantee.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
