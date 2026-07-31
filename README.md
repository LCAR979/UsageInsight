# UsageInsight

An unofficial native macOS menu-bar utility that shows your remaining Codex allowance and the next reset time.

UsageInsight is an independent open-source project and is not affiliated with or endorsed by OpenAI.

![UsageInsight showing remaining Codex allowance and reset countdown in the macOS menu bar](assets/usageinsight-preview.png)

The menu-bar title looks like this:

```text
66% · Aug 7 09:30
```

Left-click it to switch between the absolute reset date and a live countdown:

```text
66% · 6d 3h
```

Right-click for usage details, manual refresh, the Usage Dashboard, Codex CLI selection, and Quit.

## Requirements

- macOS 13 or newer
- The [Codex CLI](https://developers.openai.com/codex/cli) installed
- Codex signed in with a ChatGPT account (`codex login`)

The app talks to the local `codex app-server` process and calls its documented `account/rateLimits/read` method. Codex owns authentication and token refresh; this app never reads, stores, or logs your ChatGPT tokens.

## Build and run

```bash
make test
make live-check
make build
open "build/UsageInsight.app"
```

`make live-check` prints the current percentage, window, reset date, and countdown through the same Codex connection used by the app. The generated app is ad-hoc signed and lives at `build/UsageInsight.app`. Drag it to `/Applications` if you want to keep it there.

For development, open `Package.swift` in Xcode or use Swift Package Manager from Terminal. `make test` runs a dependency-free self-check for response decoding and menu-bar date/countdown formatting, so full Xcode is not required.

## Behavior

- Refreshes usage on launch and every five minutes.
- Updates a visible countdown every 30 seconds.
- Shows remaining capacity in green at 50% or more, orange at 20–49%, and red below 20%.
- Remembers whether you prefer reset date or countdown.
- Finds Codex from `CODEX_PATH`, your shell `PATH`, common install locations, and nvm installations.
- Lets you locate the Codex executable manually from the right-click menu.
- Shows all returned primary and secondary limit windows in the right-click menu.

## Troubleshooting

If the title shows `GPT !`, right-click it to see the error.

- **Codex CLI was not found:** choose **Locate Codex CLI…**, or install Codex and reopen the app.
- **No ChatGPT usage window is available:** run `codex login` and sign in with ChatGPT. API-key-only sessions do not expose a ChatGPT plan allowance.
- **The response format changed:** update Codex first, then rebuild this app.

## Data-source note

This app displays the ChatGPT rate-limit data returned by the local Codex app-server. It is not the OpenAI Platform Usage API, which reports API-organization activity and costs. Availability and fields can vary by ChatGPT plan and workspace.
