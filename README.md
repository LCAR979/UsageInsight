# UsageInsight

An unofficial native macOS menu-bar utility that shows your remaining Codex allowance and the next reset time.

UsageInsight is an independent open-source project and is not affiliated with or endorsed by OpenAI.

![UsageInsight showing remaining Codex allowance and reset countdown in the macOS menu bar](assets/usageinsight-preview.png)

The menu-bar title looks like this (single quota plan):

```text
66% · Aug 7 09:30
```

Since OpenAI restored separate **5-hour and weekly** quotas, a two-window plan shows the two remaining amounts as plain numbers plus the next-week reset date of the weekly window (in the same `MMM d HH:mm` date format the menu bar uses):

```text
89 | 98 · Sep 1 23:23
```

The left number (`89`) is the 5-hour window's remaining amount, the right number (`98`) is the weekly window's. The date shown is the **weekly window's next reset** by default (since that's what matters for planning); left-click switches between an absolute date and a live countdown, and clicking a quota row in the right-click menu selects its reset. Each number is colored by its own remaining level.

## Cache hit rate and context handoff

Two local-only readings are prefixed to the title.

The day's cumulative prompt-cache hit rate is always shown:

```text
CH97.9% 89 | 98 · Sep 1 23:23
```

`CH97.9%` means 97.9% of today's prompt tokens were cache reads, so only the remaining 2.1% were billed as fresh input. It is **cumulative for the local calendar day**, not per-turn: a single turn's rate swings too much to read at a glance. It always shows one decimal, because the difference between a 96% and a 98% day is roughly a factor of two in fresh input tokens. Hover the menu bar to see it spelled out in the tooltip, and `make cache-check` prints the same figure with its token counts.

The selected chat’s context fill appears only once it is worth acting on:

```text
CH97.9% CXT84.5% 89 | 98 · Sep 1 23:23
```

`CXT84.5%` is the last request's prompt size over the session's effective context window (218,423 / 258,400 above). Below **75%** the badge is hidden to keep the title short; at **75–85%** it is orange, above **85%** red. That second threshold is not a guess: across 93 recorded compactions in the histories, Codex's automatic history compaction triggered in the 80–90% band (median 85.9%). Past it the session continues from a model-written summary, so anything you still wanted to carry over is already gone — that is the moment to hand off to a new session by hand.

The selected local chat is checked every 0.5 seconds, independently of account refreshes. Right-click for the percentage and token counts, even below the warning threshold. An idle chat keeps its last recorded reading. A dash means the selection or usage record is unavailable. Run `make context-check` to check it from Terminal.

### Agents

Right-click and open **Agents** to see the selected chat’s subagents and their descendants. The menu appears when agents exist. Select an agent to open its Codex thread. Hover for its last file update. Reopen the menu for a fresh snapshot.

Working means recent activity without a later recorded terminal event. After two minutes of silence, the menu shows No recent activity. A quiet agent may still be waiting for a tool or user input. Done, Stopped and Failed reflect recorded events. Unknown means insufficient evidence. This is read-only monitoring.

The desktop log’s latest main-process `ownerRoutePath=/local/<id>` identifies the chat. The read-only `state_5.sqlite` index maps it to its rollout and agent tree. These internal formats may change. With multiple windows, the last reported route may differ from the focused window.

The two prefixes keep the badges from being mistaken for further quota numbers, and they sit before the quota numbers so the rest of the title keeps its layout. The cache badge is omitted when nothing has been recorded yet today, and a failure to read the records only drops a badge — never the usage display.

## Early-reset announcement monitor

OpenAI sometimes resets Codex/ChatGPT quotas **earlier than the scheduled time**, and the community tracks the announcements — most notably Tibo ([@thsottiaux](https://x.com/thsottiaux)), who posts reset notices on X. UsageInsight now watches these public signals and warns you when an early reset is announced, so you can adjust your usage plan before it happens.

When an early reset is detected the menu-bar title gains an orange ⚠ marker:

```text
⚠ 66% · Aug 7 09:30
```

Left-click the warning or choose the announcement in the right-click menu to compare times, see the source and open the original post. Hover over **Usage Dashboard** for the plan, last usage update and available reset credits.

**Settings** has two switches. **Reset countdown** switches between countdown and date. **Monitor reset announcements** toggles checks and shows source health and the last check time on hover. Previously saved account and CLI preferences still apply.

Data sources (all public, no API key, no cookies):

| Source | What it provides |
| --- | --- |
| Bluesky mirrors of the watchlist accounts (`app.bsky.feed.getAuthorFeed`) | Raw posts with timestamps — default accounts are two mirrors of Tibo: `thsottiaux-mirr.selfhosted.social`, `thsottiaux-bot.eurosky.social` |
| [WillTiboReset](https://github.com/EvanProgramming/willtiboreset) (`willcodexquotareset.com/api/forecast` + committed `output/prediction.json`) | Tibo's posts, structured completed/pending reset announcements, survival-model reset probabilities, latest-reset history |
| [CodexResetMonitor](https://github.com/KyleStay/codex-reset-monitor) (`snapshot.json`) | Administrator-approved reset announcements with canonical X URLs, OpenAI status incidents |

Detection is conservative: an announcement only flags the UI as **early** when it is fresh (≤ 4 days), belongs to your current quota window, and names a reset more than one hour earlier than your scheduled reset. The monitor refreshes every 10 minutes, is best-effort (a failing source never breaks usage display), and never uploads anything. No X API token is needed.

Other people have definitely hit this too — early/off-cycle resets are a documented community phenomenon. Besides the two projects above there are trackers such as codexresetradar.com and codexresets.com; WillTiboReset's history records resets on Jul 25/26/28, Aug 1 and Aug 10, 2026 (several "Tibo confirmed on X").

## Requirements

- macOS 13 or newer
- The [Codex CLI](https://developers.openai.com/codex/cli) installed
- Codex signed in with a ChatGPT account (`codex login`)

The app talks to the local `codex app-server` process and calls its documented `account/rateLimits/read` method. Codex owns authentication and token refresh; this app never reads, stores, or logs your ChatGPT tokens.

## Build and run

```bash
make test
make live-check
make cache-check        # print today's cumulative cache hit rate
make context-check      # print the selected chat’s context fill
make announcement-check   # fetch & print current reset announcements
make build
open "build/UsageInsight.app"
```

`make live-check` prints the current percentage, window, reset date, and countdown through the same Codex connection used by the app. `make cache-check` prints today's cache hit rate with its prompt and cache-read token counts, and `make context-check` prints the selected chat’s context fill. `make announcement-check` prints the latest reset announcements the monitor would surface. The generated app is ad-hoc signed and lives at `build/UsageInsight.app`. Drag it to `/Applications` if you want to keep it there.

For development, open `Package.swift` in Xcode or use Swift Package Manager from Terminal. `make test` runs a dependency-free self-check for response decoding, menu-bar date/countdown formatting, the cache-record parser, the context reader, and the announcement-detection logic, so full Xcode is not required.

## Local record data sources

The cache hit rate and the context fill are the two figures that do **not** come from the Codex app-server: its protocol reports cached tokens only per running thread, never per day or per account, so those readings come from the local rollout files under `~/.codex/sessions` (and `archived_sessions`) instead. Those directories are named by local date while records carry UTC timestamps, so day windows are taken from the parsed timestamps, and the previous day's directory is scanned too for sessions that ran past midnight. Both rollout shapes Codex has written are parsed (`token_usage_record` and the older `event_msg`/`token_count`), including collapsing the duplicate UI event that newer CLIs write alongside each durable record. The context reader reads only the tail of the selected rollout, because the last `token_count` event already carries the current numbers. Session records stay on this Mac.

## Behavior

- Refreshes usage and the cache hit rate on launch and every 30 seconds; checks reset announcements on launch and every ten minutes.
- Updates a visible countdown every 30 seconds.
- Prefixes the title with the current day's cumulative cache hit rate (see above) whenever local records have data for it.
- Adds the selected chat’s context fill once it passes 75% of the window (see above).
- Shows remaining capacity per quota window in green at 50% or more, orange at 20–49%, and red below 20% (each window is colored independently).
- With two quotas (e.g. a 5-hour window plus a 7-day weekly window) the menu bar shows **both** remaining percentages as numbers; the reset shown is the focused window's, selected by clicking a quota row in the right-click menu, and left-click toggles between the reset date and countdown.
- When an early reset is announced, the title shows an orange ⚠ marker and **left-click shows the announcement details instead of toggling the reset display** (use the right-click menu to toggle).
- Remembers whether you prefer reset date or countdown.
- Finds Codex from `CODEX_PATH`, your shell `PATH`, common install locations, and nvm installations.
- Shows all returned primary and secondary limit windows in the right-click menu.

## Troubleshooting

If the title shows `GPT !`, right-click it to see the error.

- **Codex CLI was not found:** install Codex and sign in. UsageInsight retries every 30 seconds.
- **No ChatGPT usage window is available:** run `codex login` and sign in with ChatGPT. API-key-only sessions do not expose a ChatGPT plan allowance.
- **The response format changed:** update Codex first, then rebuild this app.
- **The monitor tooltip lists a source error:** the announcement sources are best-effort and independent — a single failing source is normal (e.g., a mirror account being rate-limited). The monitor retries automatically every ten minutes.
- **The ⚠ marker won't disappear:** the monitor keeps flagging a fresh early-reset announcement for up to 4 days. Once the quota actually resets, your usage window refreshes; you can also turn the monitor off in **Settings** → **Monitor reset announcements**.

## Data-source note

This app displays the ChatGPT rate-limit data returned by the local Codex app-server. It is not the OpenAI Platform Usage API, which reports API-organization activity and costs. Availability and fields can vary by ChatGPT plan and workspace.
