#!/usr/bin/env python3
"""Show the WeightRoom dashboard/setup in a native macOS window (WKWebView). Usage: window.py [url]."""
import sys

import webview

url = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8765/"
webview.create_window("WeightRoom", url, width=1060, height=900, x=140, y=70, min_size=(780, 600))
webview.start()
