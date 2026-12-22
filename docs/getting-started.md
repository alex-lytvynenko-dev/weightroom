# Getting started

## 1. Install

```bash
git clone https://github.com/alex-lytvynenko-dev/weightroom.git
cd weightroom
./install.sh
```

`install.sh` does two things:

1. Creates a private Python environment in `.venv/` and installs two packages into it: `rumps` (the menu bar item) and `pywebview` (the native window). Nothing is installed into your system Python.
2. Builds **WeightRoom.app** on your Desktop. It is a small launcher, not a copy of the code: it starts the menu bar app from this folder and opens the window. Pass a folder to put it elsewhere: `./install.sh /Applications`.

If you move the project folder or change Python, run `./install.sh` again.

## 2. Connect Claude (optional but recommended)

WeightRoom works without Claude: it monitors memory and shows rule-based advice. To get Claude's analysis, choose one of the following in **Setup → Claude connection**.

**Claude subscription (default).** Install the [Claude Code](https://claude.com/claude-code) command-line tool and sign in once by running `claude` in Terminal. WeightRoom then calls it in the background. There is no per-request charge; each check counts toward your plan's usage limits.

**Anthropic API key.** Select *Anthropic API key*, paste the key and press **Save key**. It is stored in the macOS Keychain. Press **Test key** to verify it (one tiny request, a fraction of a cent). Pay-per-token billing applies, so read [Costs](costs.md) and set a monthly cap.

## 3. First run

Double-click **WeightRoom.app**.

- A coloured dot appears in the menu bar and the Details window opens.
- Within a few seconds the dashboard shows live memory, running local models and the top memory users.
- The first Claude check runs automatically only if memory is already not green or a local model is running. Otherwise nothing is sent until something significant changes, or you press **Check now**.

Closing the window leaves monitoring running; the menu bar item stays. Choose **Quit WeightRoom** from the menu bar item (or **Quit** in the window) to stop it.

> The menu bar item is a narrow dot by default. If you cannot see it, your menu bar may be full or a menu bar manager may be hiding it. See [Troubleshooting](troubleshooting.md#i-cannot-see-the-menu-bar-item).

## 4. Before you load a model

1. Open the **Dashboard** and find **Before you load a model**.
2. Type the model's weight size in GB (for a GGUF or safetensors model, the file size on disk is a good number), or click one of your usual models.
3. Read the verdict:
   - **Safe**: it fits with a cushion.
   - **Tight**: it fits with little to spare. Free some memory first.
   - **It will swap**: not enough available memory. The message says how much to free.
   - **Exceeds the GPU limit**: the model needs more than macOS lets the GPU wire. Use a smaller or more quantised model.
4. If something is already loaded, the verdict also shows how much headroom you would gain by unloading it.
5. Press **Check now** to have Claude look at the full picture, including the planned model, and list concrete steps.

Add the models you use often in **Setup → Model planning → Your usual models** so they appear as one-click buttons.

## 5. Start at login

**Setup → System → Start WeightRoom at login** writes a LaunchAgent (`~/Library/LaunchAgents/local.weightroom.plist`). Turn it off to remove it.

## 6. Running without the app

```bash
python3 weightroom.py                 # dashboard in your browser at http://127.0.0.1:8765
python3 weightroom.py --no-open       # start the server without opening a browser
python3 weightroom.py --once          # print one sample as JSON and exit
```

This version uses only the standard library: no virtual environment and no menu bar item. All flags are listed in the [Setup reference](setup-reference.md#command-line-flags).

## Uninstall

1. Quit WeightRoom from the menu bar item.
2. Turn off **Start at login** in Setup first (or delete `~/Library/LaunchAgents/local.weightroom.plist`).
3. Delete `~/Desktop/WeightRoom.app` and the project folder.
4. Optional cleanup:
   - Data: `rm -r ~/Library/Application\ Support/weightroom`
   - Logs: `rm ~/Library/Logs/weightroom.log`
   - API key: `security delete-generic-password -s weightroom -a anthropic-api-key`
