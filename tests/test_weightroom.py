import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import weightroom as m  # noqa: E402

VM_STAT = '''Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                    19545.
Pages wired down:                             144345.
"Translation faults":                       96901590.
Swapins:                                           0.
Swapouts:                                       1200.
'''


def sample(**kw):
    s = dict(total_gb=24, avail_gb=10, swap_used_gb=0, swapout_mbs=0, pressure=1)
    s.update(kw)
    return s


class Parsing(unittest.TestCase):
    def test_vm_stat(self):
        page, st = m.parse_vm_stat(VM_STAT)
        self.assertEqual(page, 16384)
        self.assertEqual(st["Pages wired down"], 144345)
        self.assertEqual(st["Translation faults"], 96901590)
        self.assertEqual(st["Swapouts"], 1200)

    def test_swapusage(self):
        total, used = m.parse_swapusage("total = 2048.00M  used = 1536.50M  free = 511.50M  (encrypted)")
        self.assertEqual(total, 2048 * 1024 ** 2)
        self.assertAlmostEqual(used, 1536.5 * 1024 ** 2)
        self.assertEqual(m.parse_swapusage("total = 1.50G  used = 0.00M"), (1.5 * m.GB, 0.0))

    def test_group_name(self):
        self.assertEqual(m.group_name("/Applications/Google Chrome.app/Contents/Frameworks/X/Google Chrome Helper (GPU).app/Contents/MacOS/h"), "Google Chrome")
        self.assertEqual(m.group_name("/Applications/Parallels Desktop.app/Contents/MacOS/Parallels VM.app/Contents/MacOS/prl_vm_app"), "Parallels Desktop")
        self.assertEqual(m.group_name("/usr/bin/python3.12"), "python3.12")

    def test_ps(self):
        g = m.parse_ps(" 1 1024 /Applications/Cursor.app/Contents/MacOS/Cursor\n 2 2048 /Applications/Cursor.app/Contents/Helper.app/x\n")
        self.assertEqual(g["Cursor"], {"rss": 3072 * 1024, "procs": 2})


class Evaluation(unittest.TestCase):
    def test_green(self):
        self.assertEqual(m.classify(sample())[0], "green")

    def test_amber_on_swap_use(self):
        self.assertEqual(m.classify(sample(avail_gb=4, swap_used_gb=1.5))[0], "amber")

    def test_leftover_swap_with_free_memory_is_green(self):
        # memory freed after a model unloads, but macOS still holds the old pages in swap
        status, reasons = m.classify(sample(avail_gb=12, swap_used_gb=5))
        self.assertEqual(status, "green")
        self.assertIn("left over", reasons[-1])

    def test_swap_counts_when_memory_is_tight(self):
        self.assertEqual(m.classify(sample(avail_gb=4, swap_used_gb=5))[0], "red")
        self.assertEqual(m.classify(sample(avail_gb=4, swap_used_gb=1.5))[0], "amber")

    def test_amber_on_heavy_swap_in(self):
        self.assertEqual(m.classify(sample(avail_gb=12, swap_used_gb=5, swapin_mbs=40))[0], "amber")

    def test_red_on_pressure_or_swapout(self):
        self.assertEqual(m.classify(sample(pressure=4))[0], "red")
        self.assertEqual(m.classify(sample(swapout_mbs=50))[0], "red")
        self.assertEqual(m.classify(sample(avail_gb=1))[0], "red")

    def test_fit(self):
        gpu = m.gpu_limit_gb(24)
        self.assertEqual(m.fit(sample(avail_gb=20), 8, 2, gpu)["verdict"], "safe")
        self.assertEqual(m.fit(sample(avail_gb=6), 8, 2, gpu)["verdict"], "will_swap")
        self.assertEqual(m.fit(sample(avail_gb=22), 18, 2, gpu)["verdict"], "exceeds_gpu_limit")
        self.assertIsNone(m.fit(sample(), 0, 2, gpu))

    def test_gpu_limit(self):
        self.assertAlmostEqual(m.gpu_limit_gb(24), 16.0, delta=0.1)
        self.assertEqual(m.gpu_limit_gb(24, 20480), 20.0)


def snap(**kw):
    d = dict(t=1000.0, status="green", avail_gb=8.0, used_gb=16.0, swap_used_gb=0.0, swapout_mbs=0.0,
             pressure=1, apps={"Google Chrome": 5.0, "Cursor": 1.0}, vms={"Ubuntu": "running"}, model_gb=0)
    d.update(kw)
    return d


class Changes(unittest.TestCase):
    def test_no_previous(self):
        self.assertIsNone(m.diff_snapshots(None, snap()))

    def test_unchanged_is_not_significant(self):
        self.assertFalse(m.diff_snapshots(snap(), snap(t=1300.0, avail_gb=7.8))["significant"])

    def test_detects_app_and_vm_changes(self):
        d = m.diff_snapshots(snap(), snap(t=1300.0, avail_gb=12.5, apps={"Google Chrome": 1.0, "Cursor": 1.0},
                                          vms={"Ubuntu": "suspended"}))
        self.assertTrue(d["significant"])
        self.assertEqual(d["minutes_since_previous"], 5.0)
        self.assertEqual(d["apps_changed"][0]["app"], "Google Chrome")
        self.assertEqual(d["apps_changed"][0]["delta_gb"], -4.0)
        self.assertEqual(d["vms_changed"], [{"vm": "Ubuntu", "from": "running", "to": "suspended"}])
        self.assertEqual(d["avail_gb_delta"], 4.5)

    def test_parse_analysis_tolerates_fences_and_junk(self):
        raw = '```json\n{"level":"act_now","headline":"Swapping","actions":[{"title":"Quit Chrome","frees_gb":4.8,"command":null}],"changes":[{"direction":"worse","text":"x"}],"model":{"verdict":"bogus"}}\n```'
        a = m.parse_analysis(raw)
        self.assertEqual(a["level"], "act_now")
        self.assertEqual(a["actions"][0]["frees_gb"], 4.8)
        self.assertEqual(a["model"]["verdict"], "no_model")
        self.assertEqual(m.parse_analysis('{"level":"nope"}')["level"], "caution")
        with self.assertRaises(ValueError):
            m.parse_analysis("sorry, no json")


class LocalModels(unittest.TestCase):
    PS = (" 10 8000000 /opt/homebrew/bin/llama-server -m /nonexistent/Qwen3-8B-Q4_K_M.gguf --port 8080 --api-key sk-secret\n"
          " 11 4000000 /usr/bin/python3 -m mlx_lm.server --model mlx-community/Llama-3.2-3B-4bit\n"
          " 12 5000000 /usr/bin/python3 train.py\n"
          " 13 100000 /usr/bin/python3 tiny.py\n"
          " 14 9000000 /Applications/Cursor.app/Contents/MacOS/Cursor\n")

    def test_detects_runners_and_models(self):
        found = {p["pid"]: p for p in m.detect_processes(self.PS)}
        self.assertEqual(set(found), {10, 11, 12})  # small python and Cursor ignored
        self.assertEqual(found[10]["runner"], "llama.cpp")
        self.assertEqual(found[11]["runner"], "MLX")
        self.assertEqual(found[11]["model"], "mlx-community/Llama-3.2-3B-4bit")
        self.assertIsNone(found[12]["model"])

    def test_secrets_never_leak_into_model_names(self):
        self.assertNotIn("sk-secret", str(m.detect_processes(self.PS)))

    def test_model_label(self):
        self.assertEqual(m.model_label("/x/models--unsloth--Qwen3-8B/snapshots/abc/model-00001-of-00004.safetensors"), "unsloth/Qwen3-8B")
        self.assertEqual(m.model_label("/x/a/Phi-4-Q4.gguf"), "Phi-4-Q4.gguf")

    def test_merge(self):
        out = m.merge_models([{"pid": 1, "runner": "Python", "rss_gb": 2.0, "model": None, "weights_gb": None, "source": None},
                              {"pid": 2, "runner": "Python", "rss_gb": 1.5, "model": None, "weights_gb": None, "source": None}])
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["rss_gb"], 3.5)


class Gating(unittest.TestCase):
    def test_quiet_means_no_request(self):
        self.assertEqual(m.auto_triggers(m.diff_snapshots(snap(), snap(t=1300.0, avail_gb=7.0))), [])

    def test_improvement_does_not_trigger(self):
        d = m.diff_snapshots(snap(status="red", avail_gb=1.0, swap_used_gb=4.0),
                             snap(t=1300.0, status="green", avail_gb=9.0, apps={"Google Chrome": 1.0, "Cursor": 1.0}))
        self.assertEqual(m.auto_triggers(d), [])

    def test_worsening_triggers(self):
        d = m.diff_snapshots(snap(), snap(t=1300.0, status="red", avail_gb=3.0, swap_used_gb=2.0))
        why = " ".join(m.auto_triggers(d))
        self.assertIn("green -> red", why)
        self.assertIn("swap grew", why)

    def test_model_start_triggers(self):
        d = m.diff_snapshots(snap(), snap(t=1300.0, models={"llama.cpp: Qwen": 8.0}))
        self.assertEqual(m.auto_triggers(d), ["local model started: llama.cpp: Qwen"])


class SettingsAndCost(unittest.TestCase):
    def test_validation(self):
        self.assertEqual(m.clean_setting("daily_limit", "12"), 12)
        for key, bad in (("daily_limit", 0), ("sensitivity", "wild"), ("model_auto", "gpt"), ("escalate_auto", "yes"), ("quiet_start", "25:00"),
                         ("notify_level", "loud"), ("monthly_cap_usd", -1)):
            with self.assertRaises(ValueError, msg=key):
                m.clean_setting(key, bad)
        self.assertIsNone(m.clean_setting("gpu_limit_gb", ""))
        self.assertEqual(m.clean_setting("usual_models", [{"name": " Qwen ", "gb": 5}, {"name": "", "gb": 3}]),
                         [{"name": "Qwen", "gb": 5.0}])

    def test_model_per_trigger_and_escalation(self):
        saved = dict(m.CFG.data)
        try:
            m.CFG.data.update(model_auto="claude-haiku-5-5", model_manual="claude-sonnet-5-5",
                              escalate_auto=True, backend="cli")
            self.assertEqual(m.current_model("change"), "claude-haiku-5-5")
            self.assertEqual(m.current_model("manual"), "claude-sonnet-5-5")
            hard = m.clean_analysis({"escalate": True, "escalate_reason": "VM vs model trade-off"})
            easy = m.clean_analysis({"escalate": "yes"})  # only a real true counts
            self.assertTrue(m.should_escalate("change", "claude-haiku-5-5", hard))
            self.assertFalse(m.should_escalate("change", "claude-haiku-5-5", easy))
            self.assertFalse(m.should_escalate("manual", "claude-sonnet-5-5", hard))
            m.CFG.data["escalate_auto"] = False
            self.assertFalse(m.should_escalate("change", "claude-haiku-5-5", hard))
            m.CFG.data.update(escalate_auto=True, model_manual="claude-haiku-5-5")
            self.assertFalse(m.should_escalate("change", "claude-haiku-5-5", hard))
        finally:
            m.CFG.data.clear()
            m.CFG.data.update(saved)

    def test_api_cost_matches_price_table(self):
        self.assertAlmostEqual(m.api_cost("claude-sonnet-5-5", 2600, 800), 0.0132, places=4)
        self.assertAlmostEqual(m.api_cost("claude-haiku-5-5", 1_000_000, 1_000_000), 0.60)

    def test_estimates_default_and_measured(self):
        stats = {"api_samples": 0, "api_avg_in": None, "api_avg_out": None, "per_day": None}
        e = m.estimates(stats, 20)
        self.assertFalse(e["measured"])
        self.assertIsNone(e["rows"][0]["yours"])
        stats = {"api_samples": 5, "api_avg_in": 1_000_000, "api_avg_out": 0, "per_day": 2}
        row = next(r for r in m.estimates(stats, 20)["rows"] if r["id"] == "claude-haiku-5-5")
        self.assertAlmostEqual(row["per_check"], 0.10)
        self.assertAlmostEqual(row["yours"], 6.0)

    def test_key_format_rejected_before_keychain(self):
        with self.assertRaises(ValueError):
            m.set_api_key('sk-ant-x"; rm -rf ~')

    def test_sensitivity_changes_triggers(self):
        d = m.diff_snapshots(snap(), snap(t=1300.0, avail_gb=6.5))  # 1.5 GB drop
        self.assertEqual(m.auto_triggers(d, "normal"), [])
        self.assertTrue(m.auto_triggers(d, "eager"))


if __name__ == "__main__":
    unittest.main()
