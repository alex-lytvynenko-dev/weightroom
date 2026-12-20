#!/usr/bin/env python3
"""WeightRoom - is there room for the weights? Memory advisor for local LLM users on macOS.

Built for one job: loading and running a local LLM (for example with Unsloth, llama.cpp,
MLX or Ollama) on a Mac without tipping it into heavy swapping, while everyday apps and
virtual machines are open. Watches memory locally and asks Claude for advice only when
something significant changes.

Standard library only. Advisory only: it never kills or changes anything.
"""
from __future__ import annotations

import argparse
import collections
import getpass
import json
import os
import plistlib
import re
import shlex
import subprocess
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import webbrowser
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
GB = 1024 ** 3
DEFAULT_MODEL = "claude-sonnet-5-5"

# Apps the user cares about; shown first and passed to Claude by name.
TRACKED = ["Claude", "Cursor", "Google Chrome", "Warp", "WhatsApp", "Parallels Desktop"]
# Process names that suggest a local model runner is alive.
LLM_HINT = re.compile(r"python|llama|ollama|mlx|unsloth|lm studio|lmstudio|vllm|torch", re.I)


# --------------------------------------------------------------------------- parsing

def parse_vm_stat(text: str) -> tuple[int, dict[str, int]]:
    """Return (page_size, {counter name: pages}) from `vm_stat` output."""
    m = re.search(r"page size of (\d+) bytes", text)
    page = int(m.group(1)) if m else 16384
    stats: dict[str, int] = {}
    for line in text.splitlines():
        m = re.match(r'^"?([^":]+)"?:\s+(\d+)\.?\s*$', line.strip())
        if m:
            stats[m.group(1).strip()] = int(m.group(2))
    return page, stats


def parse_swapusage(text: str) -> tuple[float, float]:
    """Parse `sysctl vm.swapusage` -> (total_bytes, used_bytes)."""
    def val(name: str) -> float:
        m = re.search(name + r"\s*=\s*([\d.]+)([KMGT])", text)
        if not m:
            return 0.0
        return float(m.group(1)) * {"K": 1024, "M": 1024 ** 2, "G": GB, "T": 1024 ** 4}[m.group(2)]
    return val("total"), val("used")


def group_name(comm: str) -> str:
    """Collapse a process path into the app it belongs to (helpers -> parent app)."""
    m = re.search(r"/([^/]+)\.app(?:/|$)", comm)
    return m.group(1) if m else os.path.basename(comm.strip()) or comm


def parse_ps(text: str) -> dict[str, dict]:
    """Aggregate `ps -axo pid=,rss=,comm=` output by app. RSS in KB."""
    groups: dict[str, dict] = {}
    for line in text.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+(.+)$", line)
        if not m:
            continue
        g = groups.setdefault(group_name(m.group(3)), {"rss": 0, "procs": 0})
        g["rss"] += int(m.group(2)) * 1024
        g["procs"] += 1
    return groups


# --------------------------------------------------------------------------- evaluation

def classify(s: dict) -> tuple[str, list[str]]:
    """Traffic-light status plus human-readable reasons."""
    red: list[str] = []
    amber: list[str] = []
    total = s["total_gb"]
    if s["pressure"] >= 4:
        red.append("macOS reports CRITICAL memory pressure")
    elif s["pressure"] == 2:
        amber.append("macOS reports memory pressure: WARN")
    if s["swapout_mbs"] > 10:
        red.append(f"heavy swap-out: {s['swapout_mbs']:.0f} MB/s")
    elif s["swapout_mbs"] > 0.5:
        amber.append(f"swapping out {s['swapout_mbs']:.1f} MB/s")
    if s["avail_gb"] < 0.08 * total:
        red.append(f"only {s['avail_gb']:.1f} GB available ({s['avail_gb'] / total:.0%})")
    elif s["avail_gb"] < 0.20 * total:
        amber.append(f"available memory low: {s['avail_gb']:.1f} GB ({s['avail_gb'] / total:.0%})")
    # macOS keeps swapped pages on disk until something touches them again, so "swap in use" stays
    # high long after a model is unloaded. It only matters while memory is tight; with plenty free
    # it is leftover from earlier and must not keep the status red.
    tight = s["avail_gb"] < 0.20 * total
    note: list[str] = []
    if s["swap_used_gb"] >= 4 and tight:
        red.append(f"{s['swap_used_gb']:.1f} GB of swap in use")
    elif s["swap_used_gb"] >= 1 and tight:
        amber.append(f"{s['swap_used_gb']:.1f} GB of swap in use")
    elif s["swap_used_gb"] >= 1:
        note.append(f"{s['swap_used_gb']:.1f} GB of swap left over from earlier (harmless while memory is free)")
    if s.get("swapin_mbs", 0) > 10:
        amber.append(f"reading back from swap: {s['swapin_mbs']:.0f} MB/s")
    if red:
        return "red", red + amber + note
    if amber:
        return "amber", amber + note
    return "green", ["memory healthy"] + note


def gpu_limit_gb(total_gb: float, wired_limit_mb: int = 0) -> float:
    """Approximate memory the GPU may wire on Apple Silicon (default ~2/3, ~3/4 above 36 GB)."""
    if wired_limit_mb > 0:
        return wired_limit_mb / 1024
    return total_gb * (0.75 if total_gb > 36 else 0.667)


def fit(s: dict, model_gb: float, overhead_gb: float, gpu_gb: float) -> dict | None:
    """Can a model of `model_gb` (weights) be loaded without swapping?"""
    if not model_gb or model_gb <= 0:
        return None
    need = model_gb * 1.1 + overhead_gb  # weights + loader slack + KV cache / activations
    headroom = s["avail_gb"] - need
    margin = max(1.5, 0.05 * s["total_gb"])  # keep a cushion for the OS and open apps
    if need > gpu_gb:
        verdict = "exceeds_gpu_limit"
    elif headroom >= margin:
        verdict = "safe"
    elif headroom >= 0:
        verdict = "tight"
    else:
        verdict = "will_swap"
    return {
        "model_gb": model_gb, "need_gb": round(need, 1), "headroom_gb": round(headroom, 1),
        "free_up_gb": round(max(0.0, need + margin - s["avail_gb"]), 1),
        "gpu_limit_gb": round(gpu_gb, 1), "verdict": verdict,
    }


# --------------------------------------------------------------------------- change tracking

def make_snapshot(s: dict, apps: dict[str, float], vms: list[dict], model_gb: float,
                  models: dict[str, float] | None = None) -> dict:
    """Compact picture of the machine at one check, used to diff against the next."""
    return {"t": s["t"], "status": s["status"], "avail_gb": round(s["avail_gb"], 2),
            "used_gb": round(s["used_gb"], 2), "swap_used_gb": round(s["swap_used_gb"], 2),
            "swapout_mbs": round(s["swapout_mbs"], 1), "pressure": s["pressure"],
            "apps": {k: round(v, 2) for k, v in apps.items()},
            "vms": {v["name"]: v["state"] for v in vms}, "model_gb": model_gb, "models": models or {}}


def diff_snapshots(prev: dict | None, cur: dict) -> dict | None:
    """What changed between two checks. Returns None when there is no earlier check."""
    if not prev:
        return None
    apps = []
    for name in set(prev["apps"]) | set(cur["apps"]):
        a, b = prev["apps"].get(name, 0.0), cur["apps"].get(name, 0.0)
        if abs(b - a) >= 0.3:
            apps.append({"app": name, "from_gb": a, "to_gb": b, "delta_gb": round(b - a, 2)})
    apps.sort(key=lambda x: abs(x["delta_gb"]), reverse=True)
    vms = [{"vm": n, "from": prev["vms"].get(n), "to": st}
           for n, st in cur["vms"].items() if prev["vms"].get(n) != st]
    pm, cm = prev.get("models", {}), cur.get("models", {})
    d = {
        "models_started": sorted(set(cm) - set(pm)), "models_stopped": sorted(set(pm) - set(cm)),
        "minutes_since_previous": round((cur["t"] - prev["t"]) / 60, 1),
        "status": [prev["status"], cur["status"]],
        "avail_gb_delta": round(cur["avail_gb"] - prev["avail_gb"], 2),
        "swap_used_gb_delta": round(cur["swap_used_gb"] - prev["swap_used_gb"], 2),
        "pressure": [prev["pressure"], cur["pressure"]],
        "apps_changed": apps[:8], "vms_changed": vms,
        "planned_model_gb": [prev["model_gb"], cur["model_gb"]],
    }
    d["significant"] = bool(
        d["status"][0] != d["status"][1] or abs(d["avail_gb_delta"]) >= 1.0
        or abs(d["swap_used_gb_delta"]) >= 0.25 or d["pressure"][0] != d["pressure"][1]
        or apps or vms or d["models_started"] or d["models_stopped"]
        or d["planned_model_gb"][0] != d["planned_model_gb"][1])
    return d


def auto_triggers(d: dict | None, sensitivity: str = "normal") -> list[str]:
    """Reasons that justify spending a Claude request. Deliberately strict: only things getting WORSE
    (or a local model starting/stopping). Improvements are shown live without calling Claude."""
    if not d:
        return []
    rank = {"green": 0, "amber": 1, "red": 2}
    avail_drop, swap_up, app_up = SENSITIVITY[sensitivity]
    why = []
    if rank[d["status"][1]] > rank[d["status"][0]]:
        why.append(f"status went {d['status'][0]} -> {d['status'][1]}")
    if d["avail_gb_delta"] <= -avail_drop:
        why.append(f"available memory fell {abs(d['avail_gb_delta']):.1f} GB")
    if d["swap_used_gb_delta"] >= swap_up:
        why.append(f"swap grew {d['swap_used_gb_delta']:.1f} GB")
    if d["pressure"][1] > d["pressure"][0]:
        why.append("memory pressure rose")
    why += [f"{a['app']} grew {a['delta_gb']:.1f} GB" for a in d["apps_changed"] if a["delta_gb"] >= app_up][:2]
    why += [f"local model started: {m}" for m in d["models_started"]]
    why += [f"local model stopped: {m}" for m in d["models_stopped"]]
    why += [f"VM {v['vm']} is running" for v in d["vms_changed"] if v["to"] == "running"]
    return why


LEVELS = ("ok", "caution", "act_now")


def clean_analysis(d: dict) -> dict:
    """Coerce Claude's JSON into the shape the UI expects."""
    def pick(v, allowed, default):
        return v if v in allowed else default

    def num(v):
        return round(float(v), 1) if isinstance(v, (int, float)) and not isinstance(v, bool) else None

    changes = [{"direction": pick(c.get("direction"), ("better", "worse", "neutral"), "neutral"),
                "text": str(c.get("text", ""))[:300]}
               for c in d.get("changes", []) if isinstance(c, dict) and c.get("text")][:8]
    actions = [{"title": str(a.get("title", ""))[:120], "why": str(a.get("why", ""))[:300],
                "frees_gb": num(a.get("frees_gb")),
                "command": (str(a["command"])[:300] if a.get("command") else None)}
               for a in d.get("actions", []) if isinstance(a, dict) and a.get("title")][:7]
    model = d.get("model") if isinstance(d.get("model"), dict) else {}
    return {
        "level": pick(d.get("level"), LEVELS, "caution"),
        "trend": pick(d.get("trend"), ("improving", "stable", "worsening", "first_check"), "stable"),
        "headline": str(d.get("headline", ""))[:140] or "Analysis complete",
        "summary": str(d.get("summary", ""))[:800],
        "changes": changes, "actions": actions,
        "model": {"verdict": pick(model.get("verdict"), ("safe", "tight", "wont_fit", "no_model"), "no_model"),
                  "note": str(model.get("note", ""))[:300]},
        "after_actions_available_gb": num(d.get("after_actions_available_gb")),
        "escalate": d.get("escalate") is True,
        "escalate_reason": str(d.get("escalate_reason") or "")[:200],
    }


def parse_analysis(text: str) -> dict:
    t = text.strip()
    t = re.sub(r"^```(?:json)?\s*|\s*```$", "", t)
    a, b = t.find("{"), t.rfind("}")
    if a < 0 or b <= a:
        raise ValueError("no JSON object in reply")
    return clean_analysis(json.loads(t[a:b + 1]))


def local_analysis(ctx: dict) -> dict:
    """Rule-based analysis used when Claude cannot be reached. Same shape as Claude's."""
    now, delta = ctx["now"], ctx.get("since_previous_check")
    level = {"green": "ok", "amber": "caution", "red": "act_now"}[now["status"]]
    changes = []
    if delta:
        if abs(delta["avail_gb_delta"]) >= 0.3:
            up = delta["avail_gb_delta"] > 0
            changes.append({"direction": "better" if up else "worse",
                            "text": f"Available memory {'up' if up else 'down'} {abs(delta['avail_gb_delta']):.1f} GB"})
        if abs(delta["swap_used_gb_delta"]) >= 0.1:
            up = delta["swap_used_gb_delta"] > 0
            changes.append({"direction": "worse" if up else "better",
                            "text": f"Swap {'grew' if up else 'shrank'} by {abs(delta['swap_used_gb_delta']):.1f} GB"})
        for a in delta["apps_changed"][:4]:
            up = a["delta_gb"] > 0
            changes.append({"direction": "worse" if up else "better",
                            "text": f"{a['app']} {'grew' if up else 'shrank'} {abs(a['delta_gb']):.1f} GB"})
    actions = [{"title": f"Quit or trim {g['app']}", "why": f"Uses about {g['gb']} GB", "frees_gb": g["gb"], "command": None}
               for g in ctx["top_apps_rss_gb"] if g["app"] in TRACKED][:4]
    for v in ctx["parallels_vms"]:
        if v["state"] == "running":
            actions.insert(0, {"title": f"Suspend VM {v['name']}", "why": f"Assigned {v['ram_gb']} GB",
                               "frees_gb": v["ram_gb"], "command": f'prlctl suspend "{v["name"]}"'})
    pm = ctx["planned_model"]
    mv = {"safe": "safe", "tight": "tight", "will_swap": "wont_fit", "exceeds_gpu_limit": "wont_fit"}.get(
        pm["verdict"] if pm else "", "no_model")
    return {"level": level, "trend": "stable", "headline": "; ".join(now["reasons"][:2]).capitalize(),
            "summary": "Rule-based summary (Claude was not available for this check).",
            "changes": changes, "actions": actions[:5],
            "model": {"verdict": mv, "note": (f"Needs ~{pm['need_gb']} GB, {now['avail_gb']} GB available" if pm else "")},
            "after_actions_available_gb": None}


# --------------------------------------------------------------------------- settings, keychain, cost

# $ per million tokens (input, output), from platform.claude.com/docs/en/about-claude/pricing
PRICE_SOURCE = "Anthropic pricing page, December 2026"
MODELS = [
    {"id": "claude-haiku-5-5", "label": "Haiku 5.5", "in": 0.10, "out": 0.50, "note": "Fastest and by far the cheapest."},
    {"id": "claude-sonnet-5-5", "label": "Sonnet 5.5", "in": 2.0, "out": 10.0, "note": "Balanced quality and cost."},
    {"id": "claude-opus-5-5", "label": "Opus 5.5", "in": 4.0, "out": 20.0, "note": "More thorough reasoning."},
    {"id": "claude-fable-5-2", "label": "Fable 5.2", "in": 8.0, "out": 40.0, "note": "Most capable; premium price."},
]
MODEL_IDS = {m["id"] for m in MODELS}
SENSITIVITY = {  # (available-memory drop GB, swap growth GB, single-app growth GB) that triggers a check
    "calm": (3.0, 1.0, 1.5), "normal": (2.0, 0.5, 1.0), "eager": (1.0, 0.25, 0.5)}
# Typical size of one check, used until real usage has been measured.
DEFAULT_TOKENS = {"in": 2600, "out": 800}

DEFAULTS = {
    "backend": None,  # "cli" (subscription) or "api"; None = cli when the claude CLI exists
    # Automatic checks read a short, pre-digested snapshot: the cheap model is enough, and it hands
    # over to the "Check now" model when it judges the situation complicated (escalate_auto).
    "model_auto": "claude-haiku-5-5", "model_manual": "claude-sonnet-5-5", "escalate_auto": True,
    "sensitivity": "normal", "min_gap_minutes": 5.0, "daily_limit": 20, "monthly_cap_usd": 5.0,
    "watched_apps": ["Claude", "Cursor", "Google Chrome", "Warp", "WhatsApp", "Parallels Desktop"],
    "overhead_gb": 2.0, "gpu_limit_gb": None, "usual_models": [],
    "notify_level": "caution", "quiet_start": "", "quiet_end": "",
    "menubar_style": "dot",  # "dot" = just the coloured dot (narrowest), "gb" = dot plus free GB
}


def _num(v, lo, hi, name):
    try:
        f = float(v)
    except (TypeError, ValueError):
        raise ValueError(f"{name} must be a number") from None
    if not lo <= f <= hi:
        raise ValueError(f"{name} must be between {lo:g} and {hi:g}")
    return f


def _hhmm(v, name):
    if v in ("", None):
        return ""
    if not re.fullmatch(r"([01]\d|2[0-3]):[0-5]\d", str(v)):
        raise ValueError(f"{name} must look like 22:30")
    return str(v)


def clean_setting(key: str, v):
    if key == "backend":
        if v not in ("cli", "api"):
            raise ValueError("backend must be cli or api")
        return v
    if key in ("model_auto", "model_manual"):
        if v not in MODEL_IDS:
            raise ValueError("unknown model")
        return v
    if key == "escalate_auto":
        if not isinstance(v, bool):
            raise ValueError("escalate_auto must be true or false")
        return v
    if key == "sensitivity":
        if v not in SENSITIVITY:
            raise ValueError("sensitivity must be calm, normal or eager")
        return v
    if key == "min_gap_minutes":
        return _num(v, 1, 240, key)
    if key == "daily_limit":
        return int(_num(v, 1, 500, key))
    if key == "monthly_cap_usd":
        return _num(v, 0, 10000, key)
    if key == "overhead_gb":
        return _num(v, 0, 64, key)
    if key == "gpu_limit_gb":
        return None if v in (None, "", 0) else _num(v, 1, 512, key)
    if key == "watched_apps":
        apps = [str(a).strip()[:60] for a in (v or []) if str(a).strip()]
        return apps[:30]
    if key == "usual_models":
        out = []
        for m in (v or [])[:20]:
            name = str(m.get("name", "")).strip()[:60]
            if name:
                out.append({"name": name, "gb": round(_num(m.get("gb"), 0.1, 512, "model size"), 1)})
        return out
    if key == "notify_level":
        if v not in ("off", "act_now", "caution"):
            raise ValueError("notify_level must be off, act_now or caution")
        return v
    if key == "menubar_style":
        if v not in ("dot", "gb"):
            raise ValueError("menubar_style must be dot or gb")
        return v
    if key in ("quiet_start", "quiet_end"):
        return _hhmm(v, key)
    raise KeyError(key)


class Settings:
    """User settings, persisted as JSON next to the check history."""

    def __init__(self):
        self.data = json.loads(json.dumps(DEFAULTS))
        self.lock = threading.Lock()

    def load(self) -> None:
        try:
            saved = json.loads((DATA_DIR / "settings.json").read_text())
        except (OSError, ValueError):
            return
        for k, v in saved.items():
            if k in DEFAULTS:
                try:
                    self.data[k] = clean_setting(k, v)
                except (ValueError, KeyError):
                    pass
        apply_settings()

    def get(self, key: str):
        return self.data[key]

    def override(self, **kw) -> None:  # in-memory only (command-line flags)
        for k, v in kw.items():
            if v is not None:
                self.data[k] = clean_setting(k, v)

    def update(self, patch: dict) -> None:
        clean = {k: clean_setting(k, v) for k, v in patch.items() if k in DEFAULTS}
        with self.lock:
            self.data.update(clean)
            try:
                DATA_DIR.mkdir(parents=True, exist_ok=True)
                (DATA_DIR / "settings.json").write_text(json.dumps(self.data, indent=1))
            except OSError as e:
                raise ValueError(f"could not save settings: {e}") from None
        apply_settings()


CFG = Settings()


def apply_settings() -> None:
    TRACKED[:] = CFG.get("watched_apps")


# ---- API key in the macOS Keychain (never in a file, never in argv)
KC_SERVICE, KC_ACCOUNT, SECURITY = "weightroom", "anthropic-api-key", "/usr/bin/security"
_key_cache: tuple[float, str] | None = None


def api_key() -> str:
    global _key_cache
    if _key_cache and time.time() - _key_cache[0] < 30:
        return _key_cache[1]
    key = sh([SECURITY, "find-generic-password", "-s", KC_SERVICE, "-a", KC_ACCOUNT, "-w"]).strip() \
        or os.environ.get("ANTHROPIC_API_KEY", "")
    _key_cache = (time.time(), key)
    return key


def set_api_key(key: str) -> None:
    global _key_cache
    if not re.fullmatch(r"sk-ant-[A-Za-z0-9_\-]{20,300}", key):
        raise ValueError("That does not look like an Anthropic API key (it should start with sk-ant-).")
    r = subprocess.run([SECURITY, "-i"], input=f'add-generic-password -s {KC_SERVICE} -a {KC_ACCOUNT} -w "{key}" -U\n',
                       capture_output=True, text=True, timeout=10)
    if r.returncode != 0:
        raise ValueError("Could not store the key in the Keychain: " + (r.stderr or r.stdout).strip()[:150])
    _key_cache = None


def delete_api_key() -> None:
    global _key_cache
    sh([SECURITY, "delete-generic-password", "-s", KC_SERVICE, "-a", KC_ACCOUNT])
    _key_cache = None


def key_hint() -> str | None:
    k = api_key()
    return f"sk-ant-…{k[-4:]}" if k else None


def backend() -> str:
    """'cli' = your Claude Pro/Max login via the `claude` CLI; 'api' = API key."""
    want = (os.environ.get("WEIGHTROOM_BACKEND") or CFG.get("backend") or "").lower()
    if want in ("cli", "api"):
        return want
    return "cli" if shutil.which("claude") else "api"


def have_key() -> bool:
    """True if Claude analysis is available with the selected backend."""
    return bool(shutil.which("claude")) if backend() == "cli" else bool(api_key())


def current_model(trigger: str = "manual") -> str:
    """Model for a check: "manual" = Check now (and escalations), anything else = automatic."""
    return os.environ.get("WEIGHTROOM_MODEL") or CFG.get("model_manual" if trigger == "manual" else "model_auto")


def should_escalate(trigger: str, used_model: str, analysis: dict) -> bool:
    """An automatic check hands over to the Check now model when it flagged the case as complicated."""
    return (trigger != "manual" and CFG.get("escalate_auto") and bool(analysis.get("escalate"))
            and not os.environ.get("WEIGHTROOM_MODEL") and used_model != current_model("manual")
            and budget_block() is None)


def claude_model_label(model_id: str) -> str:
    return next((m["label"] for m in MODELS if m["id"] == model_id), model_id)


# ---- usage ledger and cost
def record_usage(rec: dict) -> None:
    try:
        DATA_DIR.mkdir(parents=True, exist_ok=True)
        with open(DATA_DIR / "usage.jsonl", "a") as f:
            f.write(json.dumps(rec) + "\n")
    except OSError:
        pass


def read_usage() -> list[dict]:
    try:
        return [json.loads(x) for x in (DATA_DIR / "usage.jsonl").read_text().splitlines() if x.strip()]
    except (OSError, ValueError):
        return []


def api_cost(model_id: str, tin: int, tout: int) -> float:
    m = next((m for m in MODELS if m["id"] == model_id), None)
    return (tin * m["in"] + tout * m["out"]) / 1e6 if m else 0.0


def month_spend(recs: list[dict] | None = None) -> float:
    start = datetime.now().replace(day=1, hour=0, minute=0, second=0, microsecond=0).timestamp()
    return sum(r.get("cost_usd") or 0 for r in (recs if recs is not None else read_usage())
               if r.get("backend") == "api" and r["t"] >= start)


def usage_stats() -> dict:
    recs = read_usage()
    api = [r for r in recs if r.get("backend") == "api"][-30:]
    cli = [r for r in recs if r.get("backend") == "cli"][-30:]
    week = [r for r in recs if r["t"] > time.time() - 7 * 86400]
    days = max(1.0, min(7.0, (time.time() - week[0]["t"]) / 86400)) if week else 1.0
    avg = lambda rs, k: sum(r[k] for r in rs) / len(rs) if rs else None  # noqa: E731
    return {"month_spend": round(month_spend(recs), 4), "month_checks": sum(
                1 for r in recs if r["t"] >= datetime.now().replace(day=1, hour=0, minute=0, second=0).timestamp()),
            "api_avg_in": avg(api, "in"), "api_avg_out": avg(api, "out"), "api_samples": len(api),
            "cli_avg_in": avg(cli, "in"), "cli_avg_out": avg(cli, "out"), "cli_samples": len(cli),
            "per_day": round(len(week) / days, 1) if len(week) >= 3 else None}


def estimates(stats: dict, limit: int) -> dict:
    """Monthly cost per model if the work were billed through the API."""
    measured = stats["api_samples"] >= 3
    tin = stats["api_avg_in"] if measured else DEFAULT_TOKENS["in"]
    tout = stats["api_avg_out"] if measured else DEFAULT_TOKENS["out"]
    rows = []
    for m in MODELS:
        per = (tin * m["in"] + tout * m["out"]) / 1e6
        rows.append({"id": m["id"], "label": m["label"], "per_check": per, "light": per * 2 * 30,
                     "typical": per * 8 * 30, "limit": per * limit * 30,
                     "yours": per * stats["per_day"] * 30 if stats["per_day"] else None})
    return {"rows": rows, "tokens_in": round(tin), "tokens_out": round(tout), "measured": measured}


def budget_block() -> str | None:
    cap = CFG.get("monthly_cap_usd")
    if backend() == "api" and cap > 0 and month_spend() >= cap:
        return f"the monthly API cap of ${cap:.2f} is reached (${month_spend():.2f} spent this month)"
    return None


def notify_allowed(level: str) -> bool:
    nl = CFG.get("notify_level")
    if nl == "off" or (nl == "act_now" and level != "act_now"):
        return False
    qs, qe = CFG.get("quiet_start"), CFG.get("quiet_end")
    if qs and qe:
        now = datetime.now().strftime("%H:%M")
        if (qs <= now < qe) if qs <= qe else (now >= qs or now < qe):
            return False
    return True


# ---- start at login (LaunchAgent)
LOGIN_PLIST = Path.home() / "Library" / "LaunchAgents" / "local.weightroom.plist"


def login_item_enabled() -> bool:
    return LOGIN_PLIST.exists()


def set_login_item(on: bool) -> None:
    if on:
        entry = [str(HERE / "menubar.py")] if (HERE / "menubar.py").exists() else [str(HERE / "weightroom.py"), "--no-open"]
        LOGIN_PLIST.parent.mkdir(parents=True, exist_ok=True)
        LOGIN_PLIST.write_bytes(plistlib.dumps({
            "Label": "local.weightroom", "ProgramArguments": [sys.executable] + entry, "RunAtLoad": True,
            "EnvironmentVariables": {"PATH": f"{Path.home()}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                                     "USER": getpass.getuser()},
            "StandardOutPath": str(Path.home() / "Library/Logs/weightroom.log"),
            "StandardErrorPath": str(Path.home() / "Library/Logs/weightroom.log")}))
    else:
        sh(["/bin/launchctl", "bootout", f"gui/{os.getuid()}/local.weightroom"])
        LOGIN_PLIST.unlink(missing_ok=True)


# --------------------------------------------------------------------------- local model detection

WEIGHT_EXT = re.compile(r"\.(gguf|safetensors|bin|pt|pth|npz)$", re.I)
LLAMA_EXES = {"llama-server", "llama-cli", "llama-run", "llama-box", "llamafile", "llama-bench"}
PY_RUNNERS = (("mlx_lm", "MLX"), ("mlx_vlm", "MLX"), ("vllm", "vLLM"), ("unsloth", "Unsloth"),
              ("llama_cpp", "llama.cpp"), ("sglang", "SGLang"), ("ipykernel", "Jupyter kernel"))
MODEL_FLAGS = ("--model", "--model-path", "--model_path", "-hf", "--hf-repo", "--hf_repo", "--model-id",
               "--model_name_or_path", "--model-name", "--model_name")


def arg_value(args: list[str], flags: tuple[str, ...]) -> str | None:
    for i, a in enumerate(args):
        for f in flags:
            if a == f and i + 1 < len(args):
                return args[i + 1]
            if a.startswith(f + "="):
                return a[len(f) + 1:]
    return None


def model_label(path: str) -> str:
    m = re.search(r"models--([^/]+)--([^/]+)", path)  # Hugging Face cache layout
    if m:
        return f"{m.group(1)}/{m.group(2)}"
    base = os.path.basename(path.rstrip("/"))
    if base.lower().endswith(".gguf"):
        return base
    parent = os.path.basename(os.path.dirname(path))
    return parent if parent and parent not in ("snapshots", "blobs") and os.path.isfile(path) else base


def path_weights_gb(path: str) -> float | None:
    try:
        if os.path.isfile(path):
            return os.path.getsize(path) / GB
        if os.path.isdir(path):
            tot = 0
            for i, e in enumerate(os.scandir(path)):
                if i > 400:
                    break
                if e.is_file() and WEIGHT_EXT.search(e.name):
                    tot += e.stat().st_size
            return tot / GB or None
    except OSError:
        pass
    return None


def classify_process(args: list[str]) -> str | None:
    if not args:
        return None
    exe = os.path.basename(args[0]).lower()
    if exe in LLAMA_EXES:
        return "llama.cpp"
    if exe.startswith("python"):
        text = " ".join(args[1:]).lower()
        for key, name in PY_RUNNERS:
            if key in text:
                return name
        return "Python"
    return None


def detect_processes(ps_text: str) -> list[dict]:
    """Find processes that look like local-LLM workloads from `ps -axo pid=,rss=,command=` output."""
    found = []
    for line in ps_text.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+(.+)$", line)
        if not m:
            continue
        try:
            args = shlex.split(m.group(3))
        except ValueError:
            args = m.group(3).split()
        runner = classify_process(args)
        rss = int(m.group(2)) * 1024 / GB
        if not runner or rss < (1.5 if runner == "Python" else 0.3):
            continue
        flags = MODEL_FLAGS + (("-m",) if runner == "llama.cpp" else ())
        raw = arg_value(args[1:], flags)
        model = weights = None
        if raw:
            if os.path.exists(raw):
                model, weights = model_label(raw), path_weights_gb(raw)
            elif re.fullmatch(r"[\w.\-/:@]{2,80}", raw):  # a Hugging Face repo id, e.g. unsloth/Llama-3.2-3B
                model = raw
        found.append({"pid": int(m.group(1)), "runner": runner, "rss_gb": rss, "model": model,
                      "weights_gb": weights, "source": "command line" if model else None})
    return found


def merge_models(procs: list[dict]) -> list[dict]:
    groups: dict[tuple, dict] = {}
    for p in procs:
        g = groups.setdefault((p["runner"], p["model"]), {
            "runner": p["runner"], "model": p["model"], "weights_gb": p["weights_gb"],
            "source": p["source"], "rss_gb": 0.0, "pids": []})
        g["rss_gb"] += p["rss_gb"]
        g["pids"].append(p["pid"])
    out = sorted(groups.values(), key=lambda g: g["rss_gb"], reverse=True)
    for g in out:
        g["rss_gb"] = round(g["rss_gb"], 2)
        g["weights_gb"] = round(g["weights_gb"], 2) if g["weights_gb"] else None
    return out


def http_json(url: str, timeout: float = 0.4):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return json.load(r)
    except (OSError, ValueError):
        return None


def runtime_api_models() -> list[dict]:
    """Models loaded in Ollama / LM Studio, asked through their local HTTP APIs."""
    out = []
    for m in (http_json("http://127.0.0.1:11434/api/ps") or {}).get("models", []):
        gb = round(m.get("size", 0) / GB, 2)
        out.append({"runner": "Ollama", "model": str(m.get("name"))[:80], "weights_gb": gb or None,
                    "rss_gb": gb, "source": "Ollama API", "pids": [], "stop": f"ollama stop {m.get('name')}"})
    for m in (http_json("http://127.0.0.1:1234/api/v0/models") or {}).get("data", []):
        if m.get("state") == "loaded":
            out.append({"runner": "LM Studio", "model": str(m.get("id"))[:80], "weights_gb": None,
                        "rss_gb": 0.0, "source": "LM Studio API", "pids": []})
    return out


# --------------------------------------------------------------------------- system access

SYSCTL, VM_STAT, PS, OSASCRIPT = "/usr/sbin/sysctl", "/usr/bin/vm_stat", "/bin/ps", "/usr/bin/osascript"
PRLCTL = shutil.which("prlctl") or "/usr/local/bin/prlctl"
DATA_DIR = Path(os.environ.get("WEIGHTROOM_DATA_DIR") or Path.home() / "Library" / "Application Support" / "weightroom")


def sh(cmd: list[str], timeout: float = 8) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def sysctl_int(name: str) -> int:
    try:
        return int(sh([SYSCTL, "-n", name]).strip() or 0)
    except ValueError:
        return 0


class Monitor:
    def __init__(self, interval: float, model_gb: float, notify: bool):
        self.interval = interval
        self.model_gb = model_gb
        self.notify = notify
        self.total = sysctl_int("hw.memsize")
        self.chip = sh([SYSCTL, "-n", "machdep.cpu.brand_string"]).strip() or "unknown"
        self._gpu_default = gpu_limit_gb(self.total / GB, sysctl_int("iogpu.wired_limit_mb"))
        self.history: collections.deque = collections.deque(maxlen=720)  # 2 h @ 10 s
        self.groups: list[dict] = []
        self.apps: dict[str, float] = {}
        self.vms: list[dict] = []
        self.models: list[dict] = []
        self._models_at = 0.0
        self._lsof: dict[int, tuple[float, list[str]]] = {}
        self._pending = 0
        self.waiting: dict | None = None
        self._vm_at = 0.0
        self.lock = threading.Lock()
        self._prev: tuple[float, dict] | None = None
        self._last_status = "green"
        self.checks: list[dict] = self._load_checks()
        self.running_since: float | None = None
        self._started = time.time()

    @property
    def overhead_gb(self) -> float:
        return CFG.get("overhead_gb")

    @property
    def min_gap(self) -> float:
        return CFG.get("min_gap_minutes") * 60

    @property
    def daily_limit(self) -> int:
        return CFG.get("daily_limit")

    @property
    def gpu_gb(self) -> float:
        return CFG.get("gpu_limit_gb") or self._gpu_default

    # ---- sampling
    def sample(self) -> dict:
        page, vs = parse_vm_stat(sh([VM_STAT]))
        now = time.time()
        swap_total, swap_used = parse_swapusage(sh([SYSCTL, "-n", "vm.swapusage"]))
        app = max(vs.get("Anonymous pages", 0) - vs.get("Pages purgeable", 0), 0) * page
        wired = vs.get("Pages wired down", 0) * page
        comp = vs.get("Pages occupied by compressor", 0) * page
        cache = vs.get("File-backed pages", 0) * page
        used = app + wired + comp
        swapouts, swapins = vs.get("Swapouts", 0), vs.get("Swapins", 0)
        so_rate = si_rate = 0.0
        if self._prev:
            dt = max(now - self._prev[0], 0.001)
            so_rate = max(swapouts - self._prev[1]["out"], 0) * page / dt / 1e6
            si_rate = max(swapins - self._prev[1]["in"], 0) * page / dt / 1e6
        self._prev = (now, {"out": swapouts, "in": swapins})
        s = {
            "t": now, "total_gb": self.total / GB, "used_gb": used / GB, "app_gb": app / GB,
            "wired_gb": wired / GB, "compressed_gb": comp / GB, "cache_gb": cache / GB,
            "avail_gb": max(self.total - used, 0) / GB,
            "swap_used_gb": swap_used / GB, "swap_total_gb": swap_total / GB,
            "swapout_mbs": so_rate, "swapin_mbs": si_rate,
            "pressure": sysctl_int("kern.memorystatus_vm_pressure_level") or 1,
        }
        s["status"], s["reasons"] = classify(s)
        return s

    def refresh_groups(self) -> None:
        groups = parse_ps(sh([PS, "-axo", "pid=,rss=,comm="]))
        self.apps = {n: g["rss"] / GB for n, g in groups.items() if g["rss"] / GB >= 0.05}
        prev = (self.checks[-1]["snapshot"]["apps"] if self.checks else {})
        rows = [{"name": n, "gb": g["rss"] / GB, "procs": g["procs"], "prev_gb": prev.get(n),
                 "tracked": n in TRACKED, "llm": bool(LLM_HINT.search(n))}
                for n, g in groups.items()]
        rows.sort(key=lambda r: r["gb"], reverse=True)
        top = rows[:12]
        top += [r for r in rows[12:] if r["tracked"]]  # always keep watched apps visible
        self.groups = top

    def refresh_vms(self) -> None:
        if time.time() - self._vm_at < 60:
            return
        self._vm_at = time.time()
        out = sh([PRLCTL, "list", "-a", "-i", "--json"], timeout=10)
        vms = []
        try:
            for v in json.loads(out or "[]"):
                size = str(v.get("Hardware", {}).get("memory", {}).get("size", "0"))
                mb = int(re.sub(r"\D", "", size) or 0)
                vms.append({"name": v.get("Name"), "state": v.get("State"), "ram_gb": round(mb / 1024, 1)})
        except (ValueError, AttributeError):
            pass
        self.vms = vms

    def refresh_models(self) -> None:
        """Which local models are running right now (every ~20 s; cheap, local-only)."""
        if time.time() - self._models_at < 20:
            return
        self._models_at = time.time()
        procs = detect_processes(sh([PS, "-axo", "pid=,rss=,command="]))
        for p in sorted([p for p in procs if not p["model"]], key=lambda p: -p["rss_gb"])[:3]:
            if p["rss_gb"] >= 1.0:
                self._enrich_from_open_files(p)
        self.models = merge_models(procs) + runtime_api_models()

    def _enrich_from_open_files(self, p: dict) -> None:
        """No model on the command line: look for weight files the process has open or mapped."""
        cached = self._lsof.get(p["pid"])
        if cached and time.time() - cached[0] < 120:
            files = cached[1]
        else:
            out = sh(["/usr/sbin/lsof", "-p", str(p["pid"]), "-Fn"], timeout=5)
            files = sorted({ln[1:] for ln in out.splitlines() if ln.startswith("n") and WEIGHT_EXT.search(ln)})[:50]
            self._lsof[p["pid"]] = (time.time(), files)
        if files:
            p["model"] = model_label(files[0])
            p["weights_gb"] = sum((path_weights_gb(f) or 0) for f in files) or None
            p["source"] = "open files"

    def models_summary(self) -> dict[str, float]:
        return {f"{m['runner']}: {m['model'] or 'unknown model'}": m["rss_gb"] for m in self.models}

    def current_snapshot(self, s: dict) -> dict:
        return make_snapshot(s, self.apps, self.vms, self.model_gb, self.models_summary())

    def fit_now(self, s: dict | None, gb: float | None = None) -> dict | None:
        if not s:
            return None
        f = fit(s, self.model_gb if gb is None else gb, self.overhead_gb, self.gpu_gb)
        if f and self.models:
            loaded = round(sum(m["rss_gb"] for m in self.models), 1)
            f["running_models_gb"] = loaded
            f["headroom_if_unloaded_gb"] = round(f["headroom_gb"] + loaded, 1)
        return f

    # ---- main loop
    def run(self) -> None:
        while True:
            try:
                s = self.sample()
                self.refresh_groups()
                self.refresh_vms()
                self.refresh_models()
                with self.lock:
                    self.history.append(s)
                self.react(s)
            except Exception as e:  # keep the watcher alive no matter what
                print(f"[weightroom] sample failed: {e}", file=sys.stderr)
            time.sleep(self.interval)

    def auto_today(self) -> int:
        return sum(1 for c in self.checks if c["trigger"] != "manual" and c["t"] > time.time() - 86400)

    def react(self, s: dict) -> None:
        """Decide, locally and for free, whether the situation justifies a Claude request."""
        prev, self._last_status = self._last_status, s["status"]
        if s["status"] != prev and s["status"] != "green":
            print(f"[weightroom] {time.strftime('%H:%M:%S')} {prev} -> {s['status']}: {'; '.join(s['reasons'])}")
        if self.running_since or len(self.history) < 2 or not have_key():
            return
        now, last = time.time(), (self.checks[-1] if self.checks else None)
        if last:
            reasons = auto_triggers(diff_snapshots(last["snapshot"], self.current_snapshot(s)), CFG.get("sensitivity"))
        else:  # first check ever: only worth it if there is something to talk about
            reasons = (["memory is not healthy"] if s["status"] != "green" else []) + \
                      (["a local model is running"] if self.models else [])
        self.waiting = None
        if not reasons:
            self._pending = 0
            return
        self._pending += 1
        gap = 120 if s["status"] == "red" else self.min_gap  # react faster when swapping hard
        due = (last["t"] + gap) if last else 0
        if budget_block():
            self.waiting = {"reasons": reasons, "note": budget_block()}
        elif self.auto_today() >= self.daily_limit:
            self.waiting = {"reasons": reasons, "note": f"daily limit of {self.daily_limit} automatic checks reached"}
        elif self._pending >= 2 and now >= due:  # must persist ~2 samples: ignore blips
            self._pending = 0
            self.start_check("change" if last else "start")
        else:
            self.waiting = {"reasons": reasons, "at": max(due, now + self.interval)}

    # ---- model planning
    def set_model(self, gb: float) -> dict | None:
        self.model_gb = gb
        return self.fit_now(self.latest(), gb)

    # ---- state for the UI
    def latest(self) -> dict | None:
        with self.lock:
            return self.history[-1] if self.history else None

    def snapshot(self) -> dict:
        with self.lock:
            hist = list(self.history)
        cur = hist[-1] if hist else None
        brief = [{k: c[k] for k in ("id", "t", "trigger", "source")} | {
            "level": c["analysis"]["level"], "trend": c["analysis"]["trend"],
            "headline": c["analysis"]["headline"]} for c in self.checks[-15:]]
        return {
            "now": cur,
            "history": [[round(h["t"]), round(h["avail_gb"], 2), round(h["swap_used_gb"], 2),
                         round(h["swapout_mbs"], 1), h["status"]] for h in hist],
            "groups": self.groups, "vms": self.vms, "chip": self.chip,
            "fit": self.fit_now(cur), "models": self.models,
            "model_gb": self.model_gb, "interval": self.interval,
            "ai": {"available": have_key(), "backend": backend(), "model": current_model("auto"),
                   "model_label": claude_model_label(current_model("auto")),
                   "manual_model": current_model("manual"),
                   "manual_model_label": claude_model_label(current_model("manual"))},
            "latest": self.checks[-1] if self.checks else None, "timeline": brief,
            "running_since": self.running_since,
            "waiting": self.waiting,
            "live_delta": diff_snapshots(self.checks[-1]["snapshot"], self.current_snapshot(cur))
            if cur and self.checks else None,
            "usage": {"auto_today": self.auto_today(), "daily_limit": self.daily_limit,
                      "manual_today": sum(1 for c in self.checks if c["trigger"] == "manual" and c["t"] > time.time() - 86400),
                      "min_gap_minutes": round(self.min_gap / 60),
                      "month_spend": round(month_spend(), 4) if backend() == "api" else None,
                      "monthly_cap": CFG.get("monthly_cap_usd") if backend() == "api" else None},
        }

    # ---- Claude checks
    def context(self, snap: dict, delta: dict | None) -> dict:
        with self.lock:
            hist = list(self.history)
        cur = hist[-1]
        window = [h for h in hist if h["t"] >= cur["t"] - 600]
        prev = self.checks[-1] if self.checks else None
        return {
            "machine": {"chip": self.chip, "ram_gb": round(cur["total_gb"], 1),
                        "approx_gpu_wired_limit_gb": round(self.gpu_gb, 1)},
            "now": {k: round(cur[k], 2) for k in (
                "used_gb", "app_gb", "wired_gb", "compressed_gb", "cache_gb", "avail_gb",
                "swap_used_gb", "swapout_mbs", "swapin_mbs")} | {
                "pressure_level(1=normal,2=warn,4=critical)": cur["pressure"], "status": cur["status"],
                "reasons": cur["reasons"]},
            "last_10_min": {
                "min_avail_gb": round(min(h["avail_gb"] for h in window), 2),
                "max_swap_used_gb": round(max(h["swap_used_gb"] for h in window), 2),
                "max_swapout_mbs": round(max(h["swapout_mbs"] for h in window), 1),
                "avail_trend_gb": round(window[-1]["avail_gb"] - window[0]["avail_gb"], 2)},
            "top_apps_rss_gb": [{"app": g["name"], "gb": round(g["gb"], 2), "procs": g["procs"]}
                                for g in self.groups[:8]],
            "parallels_vms": self.vms,
            "local_models_running": [{k: m.get(k) for k in ("runner", "model", "weights_gb", "rss_gb", "stop")
                                      if m.get(k) is not None} for m in self.models],
            "planned_model": self.fit_now(cur),
            "previous_check": None if not prev else {
                "minutes_ago": round((time.time() - prev["t"]) / 60, 1),
                "level": prev["analysis"]["level"], "headline": prev["analysis"]["headline"],
                "actions_it_suggested": [a["title"] for a in prev["analysis"]["actions"]]},
            "since_previous_check": delta,
        }

    def start_check(self, trigger: str) -> bool:
        """Kick off a Claude check in the background. False if one is already running."""
        if trigger != "manual" and budget_block():
            return False
        with self.lock:
            if self.running_since or not self.history:
                return False
            self.running_since = time.time()
        threading.Thread(target=self._check, args=(trigger,), daemon=True).start()
        return True

    def _check(self, trigger: str) -> None:
        try:
            cur = self.latest()
            snap = self.current_snapshot(cur)
            prev = self.checks[-1] if self.checks else None
            delta = diff_snapshots(prev["snapshot"] if prev else None, snap)
            ctx = self.context(snap, delta)
            error = None
            usage = None
            model = current_model(trigger)
            escalated = None
            try:
                text, usage = ask_claude(ctx, model)
                record_usage({"t": time.time(), "trigger": trigger, **usage})  # paid for even if the reply is malformed
                analysis, source = parse_analysis(text), "claude"
                if should_escalate(trigger, model, analysis):
                    first = {"model": model, "reason": analysis["escalate_reason"], "headline": analysis["headline"]}
                    try:
                        text, usage2 = ask_claude(ctx, current_model("manual"))
                        record_usage({"t": time.time(), "trigger": trigger, "escalated": True, **usage2})
                        analysis, usage, model, escalated = parse_analysis(text), usage2, current_model("manual"), first
                    except Exception as e:  # keep the first model's answer
                        print(f"[weightroom] escalation failed: {e}", file=sys.stderr)
            except Exception as e:
                analysis, source, error = local_analysis(ctx), "local", str(e)
                print(f"[weightroom] Claude check failed: {e}", file=sys.stderr)
            check = {"id": int(time.time() * 1000), "t": time.time(), "trigger": trigger, "source": source,
                     "error": error, "usage": usage, "model": model, "escalated_from": escalated,
                     "snapshot": snap, "delta": delta, "analysis": analysis, "model_gb": self.model_gb}
            self.checks.append(check)
            self.checks = self.checks[-50:]
            self._save(check)
            worse = prev and LEVELS.index(analysis["level"]) > LEVELS.index(prev["analysis"]["level"])
            if (self.notify and trigger != "manual" and (worse or analysis["level"] == "act_now")
                    and notify_allowed(analysis["level"])):
                notify("WeightRoom: " + {"caution": "getting tight", "act_now": "act now"}.get(analysis["level"], "update"),
                       analysis["headline"])
        finally:
            self.running_since = None

    def _load_checks(self) -> list[dict]:
        try:
            lines = (DATA_DIR / "checks.jsonl").read_text().splitlines()[-50:]
            return [json.loads(x) for x in lines if x.strip()]
        except (OSError, ValueError):
            return []

    def _save(self, check: dict) -> None:
        try:
            DATA_DIR.mkdir(parents=True, exist_ok=True)
            with open(DATA_DIR / "checks.jsonl", "a") as f:
                f.write(json.dumps(check) + "\n")
        except OSError:
            pass


# --------------------------------------------------------------------------- Claude

SYSTEM = """You are the memory advisor inside WeightRoom, a macOS memory monitor. The user's goal: \
load and run a local LLM (fine-tuning/inference with Unsloth, PyTorch/MLX on Apple Silicon unified \
memory) WITHOUT hard swapping or system slowdowns. Their daily apps: Claude desktop, Cursor, Google \
Chrome, Warp, WhatsApp, and a headless Linux VM in Parallels Desktop.

You get a JSON snapshot: RAM, memory breakdown, swap activity, 10-minute trend, per-app RSS (RSS \
excludes compressed/swapped pages, so it understates apps already squeezed), Parallels VMs and the \
planned model size. You also get previous_check (what you said last time, including the actions you \
suggested) and since_previous_check (the measured changes). The key question each time is: what \
changed since the last check, is it good or bad, and what should the user do now? If an app you \
asked them to quit shrank, or a VM was suspended, credit it. If nothing important changed, say so \
briefly and do not repeat the old advice at length. Use only the data given; never invent numbers.

Reply with ONE JSON object and nothing else (no markdown fences), with exactly these keys:
{
 "level": "ok" | "caution" | "act_now",   // ok: safe to proceed; caution: tight; act_now: swapping or about to
 "trend": "improving" | "stable" | "worsening" | "first_check",
 "headline": string,   // <= 90 chars, the one-line state of things
 "summary": string,    // 2-3 plain sentences
 "changes": [ {"direction": "better" | "worse" | "neutral", "text": string} ],  // since the last check, most important first, max 5; [] on the first check
 "actions": [ {"title": string, "why": string, "frees_gb": number | null, "command": string | null} ],  // max 5, most impactful first, [] if none needed
 "model": {"verdict": "safe" | "tight" | "wont_fit" | "no_model", "note": string},
 "after_actions_available_gb": number | null,  // estimated available memory if all actions are done
 "escalate": boolean,        // see below
 "escalate_reason": string   // one short sentence when escalate is true, else ""
}
Set "escalate": true only when the case is genuinely complicated and a more capable model should \
take a second look: real trade-offs between levers (unloading a running model vs suspending the VM \
vs a smaller quant or shorter context), a planned model that only fits with hard choices or exceeds \
the GPU wired limit, signals that contradict each other, or you are unsure of the cause. Routine \
states (healthy, a clear single culprit, nothing changed) are false.
Levers for actions: suspend the Parallels VM (command: prlctl suspend "<name>") or shrink its RAM while \
stopped (prlctl set "<name>" --memsize <MB>); quit Chrome or enable Memory Saver / close heavy tabs; \
quit or restart Cursor and Claude desktop; quit WhatsApp; and model-side levers: a smaller or 4-bit \
model, shorter max sequence length, smaller batch, gradient checkpointing, closing other Python \
kernels. If the model needs more than the GPU wired limit, say so; raising it (sudo sysctl \
iogpu.wired_limit_mb=<MB>) is risky, mention it only as a last resort. Never suggest force-quitting \
system processes. "command" is only for real shell commands the user can paste; otherwise null. \
You cannot act yourself; everything is for the user to do.

local_models_running lists the local LLM runtimes/models detected on this Mac (runner, model name, \
weights size, resident memory, sometimes a "stop" command). They are the user's own workload, not \
waste: do not tell them to kill a running model unless it competes with the planned model or the Mac \
is swapping, and then say so plainly and prefer the polite way to unload it (the "stop" command, or \
quitting the runner) over pkill. Available memory already excludes running models; planned_model \
shows headroom_if_unloaded_gb when something is loaded. If a model is running and nothing is \
planned, judge whether the machine is healthy WITH that model loaded and how much room is left for \
long contexts or batch growth."""


def ask_claude(ctx: dict, model: str) -> tuple[str, dict]:
    """Returns (reply text, usage). usage = {backend, model, in, out, cost_usd}."""
    return ask_cli(ctx, model) if backend() == "cli" else ask_api(ctx, model)


def ask_cli(ctx: dict, model: str) -> tuple[str, dict]:
    """Run Claude Code headlessly so the call is billed to the logged-in subscription."""
    cmd = ["claude", "-p", "--system-prompt", SYSTEM, "--tools", "", "--no-session-persistence",
           "--disable-slash-commands", "--strict-mcp-config", "--output-format", "json", "--model", model]
    env = {k: v for k, v in os.environ.items() if k != "ANTHROPIC_API_KEY"}  # a key would switch to API billing
    env.setdefault("USER", getpass.getuser())  # the CLI finds its keychain login via $USER
    try:
        r = subprocess.run(cmd, input=json.dumps(ctx, indent=1), capture_output=True, text=True,
                           timeout=90, env=env, cwd=tempfile.gettempdir())
    except subprocess.TimeoutExpired:
        raise RuntimeError("the claude CLI did not answer within 90 s (a macOS keychain prompt may be "
                           "waiting for approval; try running `claude` once in Terminal)") from None
    out = (r.stdout or r.stderr).strip()
    try:
        obj = json.loads(r.stdout)
    except ValueError:
        obj = None
    text = (obj or {}).get("result", "") if isinstance(obj, dict) else ""
    if "not logged in" in (text or out).lower() or "/login" in (text or out):
        raise RuntimeError("the claude CLI is not logged in: run `claude` in Terminal and sign in")
    if r.returncode != 0 or not obj or obj.get("is_error") or not text.strip():
        raise RuntimeError(f"claude CLI failed: {(text or out)[:200] or r.returncode}")
    u = obj.get("usage") or {}
    tin = sum(u.get(k, 0) for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
    return text, {"backend": "cli", "model": model, "in": tin, "out": u.get("output_tokens", 0),
                  "cost_usd": None, "api_equivalent_usd": obj.get("total_cost_usd")}


def api_call(system: str, content: str, max_tokens: int, model: str) -> tuple[str, dict]:
    key = api_key()
    if not key:
        raise RuntimeError("no API key saved: add one in Setup")
    body = {"model": model, "max_tokens": max_tokens, "system": system,
            "messages": [{"role": "user", "content": content}]}
    req = urllib.request.Request(
        os.environ.get("WEIGHTROOM_API_URL", "https://api.anthropic.com/v1/messages"), data=json.dumps(body).encode(),
        headers={"x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            data = json.load(r)
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:200]
        raise RuntimeError(f"API error {e.code}: {detail}") from None
    except OSError as e:
        raise RuntimeError(f"could not reach the Anthropic API: {e}") from None
    text = "".join(b.get("text", "") for b in data.get("content", []) if b.get("type") == "text").strip()
    if not text:
        raise RuntimeError("empty response")
    u = data.get("usage") or {}
    tin = u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0) + u.get("cache_read_input_tokens", 0)
    tout = u.get("output_tokens", 0)
    return text, {"backend": "api", "model": model, "in": tin, "out": tout, "cost_usd": api_cost(model, tin, tout)}


def ask_api(ctx: dict, model: str) -> tuple[str, dict]:
    return api_call(SYSTEM, json.dumps(ctx, indent=1), 1500, model)


def test_api_key() -> dict:
    """One tiny Haiku call (a fraction of a cent) to prove the saved key works."""
    try:
        _, usage = api_call("Reply with the single word: ok", "ping", 8, "claude-haiku-5-5")
    except Exception as e:
        return {"ok": False, "error": str(e)}
    record_usage({"t": time.time(), "trigger": "key_test", **usage})
    return {"ok": True, "cost_usd": usage["cost_usd"]}


def notify(title: str, msg: str) -> None:
    sh([OSASCRIPT, "-e", "on run argv", "-e",
        "display notification (item 1 of argv) with title (item 2 of argv)", "-e", "end run", msg, title])


# --------------------------------------------------------------------------- web server

def make_handler(mon: Monitor, port: int):
    allowed_hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):  # quiet
            pass

        def _send(self, code: int, body: bytes, ctype: str) -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _json(self, obj, code: int = 200) -> None:
            self._send(code, json.dumps(obj).encode(), "application/json")

        def _guard(self) -> bool:
            self.route = self.path.split("?", 1)[0]
            # Block DNS-rebinding and cross-site requests to this local-only API.
            if self.headers.get("Host", "") not in allowed_hosts:
                self._json({"error": "bad host"}, 403)
                return False
            if self.command == "POST" and self.headers.get("X-WeightRoom") != "1":
                self._json({"error": "missing header"}, 403)
                return False
            return True

        def do_GET(self):
            if not self._guard():
                return
            if self.route == "/":
                self._send(200, (HERE / "index.html").read_bytes(), "text/html; charset=utf-8")
            elif self.route == "/api/state":
                self._json(mon.snapshot())
            elif self.route == "/api/settings":
                stats = usage_stats()
                self._json({"settings": CFG.data, "models": MODELS, "price_source": PRICE_SOURCE,
                            "key_hint": key_hint(), "cli_found": bool(shutil.which("claude")),
                            "backend": backend(), "stats": stats, "estimates": estimates(stats, CFG.get("daily_limit")),
                            "login_item": login_item_enabled(), "sensitivity": SENSITIVITY,
                            "data_dir": str(DATA_DIR), "gpu_default": round(mon._gpu_default, 1), "env_override": bool(os.environ.get("WEIGHTROOM_BACKEND") or os.environ.get("WEIGHTROOM_MODEL"))})
            else:
                self._json({"error": "not found"}, 404)

        def do_POST(self):
            if not self._guard():
                return
            n = min(int(self.headers.get("Content-Length") or 0), 65536)
            try:
                payload = json.loads(self.rfile.read(n) or b"{}")
            except ValueError:
                return self._json({"error": "bad json"}, 400)
            if self.route == "/api/model":
                try:
                    gb = min(max(float(payload.get("gb", 0)), 0.0), 512.0)
                except (TypeError, ValueError):
                    return self._json({"error": "gb must be a number"}, 400)
                self._json({"ok": True, "fit": mon.set_model(gb), "model_gb": gb})
            elif self.route == "/api/check":
                block = budget_block()
                if block and not payload.get("force"):
                    return self._json({"started": False, "blocked": block})
                self._json({"started": mon.start_check("manual"), "running_since": mon.running_since})
            elif self.route == "/api/settings":
                try:
                    CFG.update(payload)
                except (ValueError, KeyError, TypeError, AttributeError) as e:
                    return self._json({"ok": False, "error": str(e)}, 400)
                self._json({"ok": True})
            elif self.route == "/api/key":
                try:
                    if payload.get("clear"):
                        delete_api_key()
                    else:
                        set_api_key(str(payload.get("key", "")).strip())
                except ValueError as e:
                    return self._json({"ok": False, "error": str(e)}, 400)
                self._json({"ok": True, "key_hint": key_hint()})
            elif self.route == "/api/key/test":
                self._json(test_api_key())
            elif self.route == "/api/clear-history":
                mon.checks = []
                (DATA_DIR / "checks.jsonl").unlink(missing_ok=True)
                self._json({"ok": True})
            elif self.route == "/api/login-item":
                try:
                    set_login_item(bool(payload.get("enabled")))
                except OSError as e:
                    return self._json({"ok": False, "error": str(e)}, 500)
                self._json({"ok": True, "login_item": login_item_enabled()})
            elif self.route == "/api/quit":
                self._json({"ok": True})
                threading.Timer(0.3, lambda: os._exit(0)).start()
            else:
                self._json({"error": "not found"}, 404)

    return H


# --------------------------------------------------------------------------- main

def load_env_files() -> None:
    for p in (HERE / ".env", Path.home() / ".config" / "weightroom" / "env"):
        try:
            for line in p.read_text().splitlines():
                m = re.match(r"^\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)\s*=\s*(.*?)\s*$", line)
                if m and not line.lstrip().startswith("#"):
                    os.environ.setdefault(m.group(1), m.group(2).strip("'\""))
        except OSError:
            pass


def main() -> int:
    load_env_files()
    ap = argparse.ArgumentParser(description="Memory watcher with Claude analysis (macOS).")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--interval", type=float, default=10, help="seconds between local samples (default 10)")
    ap.add_argument("--min-gap-minutes", type=float, default=None,
                    help="minimum time between automatic Claude checks (default 5; red status uses 2)")
    ap.add_argument("--daily-limit", type=int, default=None,
                    help="max automatic Claude checks per 24 h (default 20); manual checks are not limited")
    ap.add_argument("--model-gb", type=float, default=0, help="size of the model weights you plan to load")
    ap.add_argument("--overhead-gb", type=float, default=None, help="KV cache/activation allowance (default from Setup)")
    ap.add_argument("--no-notify", action="store_true", help="no macOS notifications")
    ap.add_argument("--no-open", action="store_true", help="don't open the browser")
    ap.add_argument("--once", action="store_true", help="print one sample as JSON and exit")
    args = ap.parse_args()

    if sys.platform != "darwin":
        print("WeightRoom only supports macOS.", file=sys.stderr)
        return 1
    CFG.load()
    CFG.override(min_gap_minutes=args.min_gap_minutes, daily_limit=args.daily_limit, overhead_gb=args.overhead_gb)
    mon = Monitor(args.interval, args.model_gb, notify=not args.no_notify)
    if args.once:
        mon.sample()
        time.sleep(1)
        s = mon.sample()
        mon.refresh_groups()
        print(json.dumps({"sample": s, "top": mon.groups[:8]}, indent=2))
        return 0

    threading.Thread(target=mon.run, daemon=True).start()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(mon, args.port))
    url = f"http://127.0.0.1:{args.port}"
    print(f"WeightRoom running at {url}  (local sampling every {args.interval:g}s; Claude is asked only when "
          f"something significant changes, max {CFG.get('daily_limit')}/day, via {backend()} "
          f"({claude_model_label(current_model('auto'))}, Check now {claude_model_label(current_model('manual'))}){'' if have_key() else ' - OFF: configure it in Setup'})")
    if not args.no_open:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nbye")
    return 0


if __name__ == "__main__":
    sys.exit(main())
