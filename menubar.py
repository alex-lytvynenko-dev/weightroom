#!/usr/bin/env python3
"""WeightRoom as a menu bar app: live status at a glance, details and setup in a native window.

Runs the monitor and its local web server in background threads of this process; the window
(window.py) is a separate process so it can be opened and closed freely.
"""
import subprocess
import sys
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path

import rumps
from AppKit import NSApplication, NSApplicationActivationPolicyAccessory

import weightroom as m

PORT = 8765
URL = f"http://127.0.0.1:{PORT}/"
HERE = Path(__file__).resolve().parent
DOT = {"green": "🟢", "amber": "🟡", "red": "🔴"}
LEVEL = {"ok": "OK", "caution": "Caution", "act_now": "Act now"}
STATUS_LEVEL = {"green": "ok", "amber": "caution", "red": "act_now"}


class WeightRoomBar(rumps.App):
    def __init__(self, mon: m.Monitor):
        super().__init__("WeightRoom", title="WeightRoom", quit_button=None)
        self.mon = mon
        self.window: subprocess.Popen | None = None
        self._sig = None
        self.timer = rumps.Timer(self.refresh, 4)
        self.timer.start()

    # ---- window
    def open_window(self, fragment: str = "") -> None:
        if self.window and self.window.poll() is None:
            self.window.terminate()  # reopen on the requested page
        self.window = subprocess.Popen([sys.executable, str(HERE / "window.py"), URL + fragment])

    # ---- menu content
    def refresh(self, _=None) -> None:
        snap = self.mon.snapshot()
        s = snap["now"]
        if not s:
            return
        busy = " …" if snap["running_since"] else ""
        wide = m.CFG.get("menubar_style") == "gb"  # the dot alone is narrow enough for a crowded, notched menu bar
        self.title = f"{DOT[s['status']]} {s['avail_gb']:.1f} GB{busy}" if wide else f"{DOT[s['status']]}{busy}"
        c = snap["latest"]
        a = c["analysis"] if c else None
        rows: list = []
        if a:
            # Improvements never trigger a (paid) Claude check, so the last verdict can be older and
            # worse than what the monitor sees now. Label it as earlier instead of showing it as current.
            stale = m.LEVELS.index(a["level"]) > m.LEVELS.index(STATUS_LEVEL[s["status"]])
            prefix = f"Earlier ({m.datetime.fromtimestamp(c['t']):%H:%M}), " if stale else ""
            rows.append((f"{prefix}{LEVEL[a['level']]}: {a['headline']}"[:90], None))
            if stale:
                rows.append((f"Now: {LEVEL[STATUS_LEVEL[s['status']]]}, {s['reasons'][0]}"[:90], None))
            rows.append((f"Trend: {a['trend'].replace('_', ' ')}  ·  checked {m.datetime.fromtimestamp(c['t']):%H:%M}", None))
        else:
            rows.append(("Local monitoring only (Claude not asked yet)", None))
        rows.append((f"Available {s['avail_gb']:.1f} GB  ·  swap {s['swap_used_gb']:.1f} GB  ·  "
                     f"{ {1: 'normal', 2: 'warn', 4: 'critical'}.get(s['pressure'], s['pressure']) } pressure", None))
        for mdl in snap["models"][:3]:
            gb = mdl["weights_gb"] or mdl["rss_gb"]
            rows.append((f"Model: {mdl['model'] or mdl['runner']}  ({gb:.1f} GB)"[:90], None))
        if a and a["actions"]:
            rows.append(None)
            rows += [(f"{i}. {x['title']}"[:90], None) for i, x in enumerate(a["actions"][:3], 1)]
        sig = (tuple(r[0] if r else None for r in rows), bool(snap["running_since"]))
        if sig != self._sig:  # rebuild only on change so an open menu does not flicker
            self._sig = sig
            self.menu.clear()
            for r in rows:
                if r is None:
                    self.menu.add(rumps.separator)
                else:
                    self.menu.add(rumps.MenuItem(r[0]))
            self.menu.add(rumps.separator)
            self.menu.add(rumps.MenuItem("Check now", callback=self.check_now))
            self.menu.add(rumps.MenuItem("Details…", callback=lambda _: self.open_window()))
            self.menu.add(rumps.MenuItem("Settings…", callback=lambda _: self.open_window("#setup")))
            self.menu.add(rumps.separator)
            self.menu.add(rumps.MenuItem("Quit WeightRoom", callback=self.quit))

    # ---- actions
    def check_now(self, _) -> None:
        block = m.budget_block()
        if block and not rumps.alert("Check anyway?", f"Blocked: {block}.", ok="Run anyway", cancel="Cancel"):
            return
        self.mon.start_check("manual")
        self.refresh()

    def quit(self, _) -> None:
        if self.window and self.window.poll() is None:
            self.window.terminate()
        rumps.quit_application()


def main() -> int:
    m.load_env_files()
    m.CFG.load()
    mon = m.Monitor(10, 0, notify=True)
    try:
        server = ThreadingHTTPServer(("127.0.0.1", PORT), m.make_handler(mon, PORT))
    except OSError:
        print("WeightRoom is already running (port in use).")
        return 0
    threading.Thread(target=mon.run, daemon=True).start()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    NSApplication.sharedApplication().setActivationPolicy_(NSApplicationActivationPolicyAccessory)  # no Dock icon
    WeightRoomBar(mon).run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
