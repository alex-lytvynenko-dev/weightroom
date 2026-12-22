# How it works

## Overview

```
                      every 10 s, local and free
   kernel counters, ps  ─────────►  sample ─► status (green / amber / red)
   Ollama / LM Studio APIs                          │
   prlctl (Parallels)                               ▼
                                          change detector ──► "worse?" ──► Claude check
                                                                              │
   Setup (settings, API key) ◄────── dashboard / menu bar ◄── analysis ◄──────┘
```

weightroom is one process (the menu bar app) with three parts:

- **Monitor** (a background thread): samples memory, finds running models, decides when to ask Claude, runs checks and stores their results.
- **Local web server** (a background thread, `127.0.0.1:8765`): serves the dashboard page and a small JSON API ([HTTP API](http-api.md)).
- **Menu bar item**: shows the status and opens the window.

The window is a separate process (the same program started as `weightroom window`, a native WebKit view of the dashboard page) so it can be opened and closed freely without touching the monitor. It ends when another app comes to the front, so the web page only uses memory while you look at it.

## What is measured

All numbers come from macOS itself: the kernel's memory statistics (the ones `vm_stat` prints), `sysctl` values and `ps`.

| Quantity | Definition |
|---|---|
| App memory | Anonymous pages minus purgeable pages. |
| Wired | Memory that cannot be paged out. On Apple Silicon this includes GPU-resident model weights. |
| Compressed | Memory occupied by the compressor. |
| Used | App + wired + compressed (the same idea as Activity Monitor's *Memory Used*). |
| **Available** | Total − used. This is the headline number: how much can be handed out before the system has to swap. |
| File cache | File-backed pages. Shown separately; the system reclaims it on demand, so it counts as available. |
| Swap used | `sysctl vm.swapusage`. |
| Swap-out / swap-in rate | Change in the `Swapouts` / `Swapins` counters between samples, converted to MB/s. |
| Pressure level | `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warn, 4 critical. |
| Per-app memory | Resident size (RSS) from `ps`, summed by the owning application. Helper processes are grouped under their parent app. RSS excludes memory that is compressed or swapped, so it understates an app that is already being squeezed. |

## Status: green, amber, red

The status comes only from local numbers; it never waits for Claude.

| Signal | Amber | Red |
|---|---|---|
| System pressure | warn | critical |
| Swap-out rate | above 0.5 MB/s | above 10 MB/s |
| Available memory | below 20% of RAM | below 8% of RAM |
| Swap in use, while available memory is below 20% | 1 GB or more | 4 GB or more |
| Swap-in rate | above 10 MB/s | |

macOS keeps swapped-out pages on disk until something reads them back, so swap in use stays high long after a model is unloaded. With plenty of memory available that leftover swap is harmless, so it is listed as a note and does not change the status.

Any red signal makes the status red; otherwise any amber signal makes it amber.

## The model-fit check

Given the weights size of a planned model:

```
needed   = weights × 1.1 + overhead          (overhead defaults to 2 GB: KV cache and activations)
headroom = available − needed
margin   = max(1.5 GB, 5% of RAM)            (a cushion for the OS and open apps)
```

| Verdict | Condition |
|---|---|
| Exceeds the GPU limit | needed > GPU memory limit |
| Safe | headroom ≥ margin |
| Tight | 0 ≤ headroom < margin |
| Will swap | headroom < 0 |

The GPU memory limit is the macOS default (about 2/3 of RAM up to 36 GB, 3/4 above) unless `iogpu.wired_limit_mb` is set on the machine or you override it in Setup. weightroom only reads it. If models are running, the result also shows how much headroom you would have if they were unloaded.

The formula is a rule of thumb. Long contexts, large batches and some loaders need more than the 1.1× slack and 2 GB overhead; raise the overhead in Setup if you routinely run long contexts.

## Local model detection

Every ~20 seconds weightroom looks for local-LLM workloads:

| Runner | How it is found | Model name and size from |
|---|---|---|
| llama.cpp | process name `llama-server`, `llama-cli`, `llama-run`, `llama-box`, `llamafile`, `llama-bench` | the `-m` / `--model` argument; size from the file |
| MLX | Python process whose arguments contain `mlx_lm` or `mlx_vlm` | `--model` |
| vLLM, SGLang | Python process with `vllm` / `sglang` in its arguments | `--model` |
| Unsloth | Python process with `unsloth` in its arguments | open weight files |
| Jupyter kernel | Python process with `ipykernel` in its arguments | open weight files |
| Python (generic) | Any Python process using 1.5 GB or more | open weight files |
| Ollama | HTTP API at `127.0.0.1:11434` (`/api/ps`) | the API (loaded models and sizes) |
| LM Studio | HTTP API at `127.0.0.1:1234` (`/api/v0/models`, loaded models only) | the API |

Named runners are reported when they use at least 0.3 GB. When a process has no model on its command line and uses at least 1 GB, weightroom lists its open files (`lsof`, for the three largest such processes, cached for 2 minutes) and looks for weight files (`.gguf`, `.safetensors`, `.bin`, `.pt`, `.pth`, `.npz`). Hugging Face cache paths become `org/model` names. Weights size is the size of the files on disk.

Only model names, runner names, sizes and memory use leave the detection step. Command lines are used locally to find the model and are never sent to Claude, so tokens or keys passed as arguments stay private.

## When Claude is asked

Claude is a *consultant called on demand*, not a polling loop. The decision is made locally, on every sample:

1. Compare the current state with the snapshot taken at the last check.
2. List **worsening** triggers (thresholds depend on the sensitivity setting; values below are for *Normal*):

   | Trigger | Calm | Normal | Eager |
   |---|---|---|---|
   | Available memory drops by | 3 GB | 2 GB | 1 GB |
   | Swap grows by | 1 GB | 0.5 GB | 0.25 GB |
   | One app grows by | 1.5 GB | 1 GB | 0.5 GB |

   Plus, at every sensitivity: the status gets worse (green→amber, amber→red, green→red), pressure rises, a local model starts or stops, or a Parallels VM starts running.
3. A trigger must persist for **two consecutive samples** (about 20 seconds). This filters out blips.
4. A check starts only if Claude is connected (a signed-in `claude` command or a saved key), the last check is at least the **minimum gap** old (5 minutes by default; a fixed 2 minutes while the status is red), and the **daily limit** of automatic checks has not been reached, and the API **monthly cap** (if any) has not been reached.

Never triggers a check: memory getting *better*, a quiet machine, or changing the planned model size. The very first check (when there is no history yet) happens only if memory is not healthy or a local model is running.

You can press **Check now** at any time. Manual checks are not limited by the gap or daily limit; if the API cap is reached you are asked to confirm.

The dashboard shows the live difference since the last check and explains what it is waiting for ("Change detected… Claude will be asked at ~14:20 if it persists").

## What a check does

1. Build a **snapshot**: status, available memory, swap, pressure, per-app memory, VM states, running models, planned model size.
2. Compute the **delta** against the previous check's snapshot: memory and swap change, apps that grew or shrank by at least 0.3 GB, VMs that changed state, models that started or stopped.
3. Build the **context** for Claude: machine facts (chip, RAM, GPU limit), the current numbers, a 10-minute trend, the top 8 apps, VMs, running models, the planned-model fit, the previous check's headline and the *titles* of the actions it suggested, and the delta.
4. Call Claude (through the `claude` command or the API) with a fixed system prompt that asks for one JSON object. Claude is told to judge what changed, credit actions the user seems to have taken, avoid repeating old advice when nothing changed, and treat running models as the user's workload rather than waste.
5. Parse and clean the reply. If Claude is unreachable or the reply is not valid, a **rule-based analysis** in the same format is shown, with the reason.
6. Store the check (`checks.jsonl`), record its token usage (`usage.jsonl`), and, for automatic checks that worsen the level or reach "act now", send a macOS notification (subject to your notification settings and quiet hours).

### The analysis format

```json
{
  "level": "ok | caution | act_now",
  "trend": "improving | stable | worsening | first_check",
  "headline": "one line, up to 90 characters",
  "summary": "two or three sentences",
  "changes": [{"direction": "better | worse | neutral", "text": "..."}],
  "actions": [{"title": "...", "why": "...", "frees_gb": 4.8, "command": "optional shell command or null"}],
  "model": {"verdict": "safe | tight | wont_fit | no_model", "note": "..."},
  "after_actions_available_gb": 12.5
}
```

The dashboard renders this as a verdict banner with trend, a "what changed" list with ▲/▼ markers, a numbered action list (memory freed, copy buttons for commands), the expected available memory if you follow the steps, and the planned-model verdict.

## Data kept on disk

See [Setup reference → Files](setup-reference.md#files). The check history keeps the last 50 checks in memory and all of them in `checks.jsonl`; the usage ledger records token counts only.
