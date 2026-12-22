# Privacy and security

## What weightroom does not do

- It does not change your system. It never kills a process, quits an app, purges memory or edits system settings. Suggested commands (for example `prlctl suspend <vm>` or `ollama stop <model>`) are shown for you to read and run yourself.
- It does not use the network for monitoring. Sampling uses local system tools and local ports only.
- It has no account, analytics or telemetry.

## What is sent to Claude

Only on a check, and only this:

- Machine facts: chip name, total RAM and the GPU memory limit.
- Numbers: available, used, wired and compressed memory, swap, pressure level, and a 10-minute trend.
- The names and resident memory of the top 8 applications.
- Parallels VM names, states and assigned RAM.
- Detected local models: runner, model name, weights size and memory.
- The size of the model you plan to load, and the fit calculation.
- The headline and the action *titles* from the previous check, and the computed difference since then.

**Never sent:** process command lines (they can contain keys or tokens), file contents, tab titles, window titles, file paths other than a model name derived from a path, environment variables, your name, email or any account detail.

With the subscription connection the data goes through the `claude` command to Anthropic under your own sign-in, exactly as if you had typed it. With the API connection it goes directly to `api.anthropic.com` over HTTPS. The system prompt asks for one JSON object and no tools are enabled, so Claude cannot read files or run anything on your Mac.

## The API key

- Stored only in the macOS Keychain (service `weightroom`, account `anthropic-api-key`).
- Written with `security -i`, reading the command from standard input, so the key never appears in a process list or command line.
- Never written to settings, history, logs or `.env` files by weightroom, never shown again after saving (only a hint such as `sk-ant-…ab12`), and sent only to Anthropic.
- Format-checked before saving. **Test key** makes one tiny request to confirm it works.
- **Remove key** deletes the Keychain item. Manual equivalent: `security delete-generic-password -s weightroom -a anthropic-api-key`.

The first time the Keychain is used, macOS may ask permission. If you choose *Always Allow*, later reads are silent.

## The local web server

The dashboard is served by a small HTTP server inside the app.

- It listens on `127.0.0.1` only, so other machines on your network cannot reach it.
- Every request must carry a `Host` header of `127.0.0.1` or `localhost` with the right port. This blocks DNS-rebinding attacks, where a malicious web page tricks your browser into talking to a local server under another name.
- Every `POST` must carry the header `X-WeightRoom: 1`. A web page in your browser cannot add a custom header to a cross-site request without your server's permission, so other sites cannot change your settings, trigger checks or quit the app.
- The API never returns your API key.
- Settings are validated on the server (types, ranges and allowed values) and unknown keys are rejected.
- Responses disable caching.

Other programs running as your user can still talk to the server, as they can to any local service. Nothing it exposes can change the system, and it cannot reveal the key.

## Stored data

History and usage are plain text files in `~/Library/Application Support/weightroom/`. They contain memory numbers, app names, model names and Claude's advice. They contain no key and no command lines. **Clear history** in Setup deletes the check history; deleting the folder removes everything.

## Reporting a security issue

Please open a private security advisory on the GitHub repository rather than a public issue.
