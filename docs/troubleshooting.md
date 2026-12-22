# Troubleshooting

## I cannot see the menu bar item

First check that weightroom is running: open `http://127.0.0.1:8765` in a browser. If the dashboard loads, it is running.

The item is a small coloured dot (🟢 🟡 🔴), and it can be hidden for reasons that have nothing to do with weightroom:

- **The menu bar is full.** On a Mac with a notch, items that do not fit left of the notch are hidden, with no warning. Quit a few menu bar apps, or remove items in System Settings → Control Center.
- **A menu bar manager is hiding it.** Apps such as Ice or Bartender hide new items by default. Open its hidden section (the « or › icon), then hold Cmd and drag the weightroom dot into the visible area.
- **Make it narrower.** Setup → System → *Menu bar item* → *Coloured dot only* (the default). The *Dot and free memory* style is wider.

You do not need the menu bar item to use weightroom: double-click **WeightRoom.app** to open the window, or use the browser.

## Nothing happens when I double-click WeightRoom.app

- Run `./install.sh` again, then try again.
- Read the log: `cat ~/Library/Logs/weightroom.log`.
- Start it by hand to see errors: `~/Desktop/WeightRoom.app/Contents/MacOS/weightroom menubar`.
- macOS may ask you to allow the app the first time. Choose *Open*.

## "WeightRoom is already running (port in use)"

Another copy, or another program, holds port 8765. Quit weightroom from its menu bar item and start it again. To use a different port with the browser version: `swift run -c release weightroom --port 8800`.

## The window closes when I switch to another app

That is intended: the page uses far more memory than the menu bar item, so it is only kept while you use it. To watch the dashboard next to other windows, open `http://127.0.0.1:8765` in a browser.

## The window is blank or tiny

The window is a separate process. Close it and choose **Details…** again. If it is still wrong, open `http://127.0.0.1:8765` in a browser; the same page is served there.

## Claude does not answer, or says "not signed in"

- **Subscription:** run `claude` in Terminal and sign in once. weightroom needs the `claude` command to be installed and signed in. Setup shows whether it was found.
- **API key:** Setup → *Test key*. If it fails, check the key, your Anthropic billing and your network.
- The first Keychain access may show a macOS prompt; if nobody answers it, the check times out after 90 seconds. Answer it and press **Check now** again.
- While Claude is unavailable, weightroom shows rule-based advice in the same layout and says why.

## It never asks Claude

That is by design: automatic checks need a worsening that lasts about 20 seconds. See the dashboard's "waiting" line to see what it is waiting for. A quiet or improving machine sends nothing. Press **Check now** for an immediate analysis, or choose a more *eager* sensitivity. Also check the daily limit and the monthly cap in Setup.

## It asks Claude too often

Raise the sensitivity to *Calm*, increase the minimum gap, lower the daily limit, or switch to a cheaper model. See [Costs](costs.md).

## The numbers differ from Activity Monitor

Both use the same system counters, but weightroom's *Available* subtracts app, wired and compressed memory from the total, and per-app figures are resident memory. Treat small differences as normal. Model weights loaded into GPU memory are mostly *wired*, so they appear in Wired rather than in an app's row; weightroom shows the weights size next to the model.

## A local model is not detected

Detection covers llama.cpp executables, MLX, vLLM, SGLang, Unsloth, Jupyter and large Python processes, Ollama (port 11434) and LM Studio (port 1234). If you run something else, it may still show as a large process in the app list. Detection can take up to about 20 seconds to notice a change. An Ollama or LM Studio server on a non-default port is not seen.

## The Parallels VM is not listed

weightroom reads VMs with `prlctl`. Install Parallels Desktop and make sure `prlctl` works in Terminal.

## Reset everything

Quit weightroom, then remove its data folder: `rm -r ~/Library/Application\ Support/weightroom`. Settings return to defaults on the next start. The API key is separate; remove it in Setup or with `security delete-generic-password -s weightroom -a anthropic-api-key`.
