# UsageInsight

An unofficial native macOS menu-bar utility that shows your remaining Codex allowance. UsageInsight is independent and is not affiliated with or endorsed by OpenAI.

[Download for Apple silicon](https://github.com/LCAR979/UsageInsight/releases/latest) · [Product website](https://lcar979.github.io/)

macOS 13+. This build uses an ad hoc signature and has no Apple notarization. macOS may block it. Build from source if preferred.

## License

[MIT License](LICENSE) © 2026 LCAR979.

## Reading the menu bar

| Menu bar | Meaning |
| --- | --- |
| `84%` | One quota window with 84% remaining |
| `78% 84%` | The selected chat has used 78% of its context. The quota has 84% remaining. |
| `89% 98%` on a two-window plan with low context use | 89% left for five hours and 98% left for the week |

The app shows the quota windows Codex returns for your account. Hover or click for labeled values, reset times and today's cache hit rate. Both left-click and right-click open the same menu. For full account details, visit [ChatGPT usage settings](https://chatgpt.com/settings/usage).

## Cache hit rate and context handoff

At **75%** context use, the selected chat's context percentage appears in orange to the left of all quotas. At **85%** it turns red. After compaction or a chat switch, it disappears when usage drops below 75%. The thresholds are based on 93 observed compactions (median 85.9%) and do not predict an exact reset point.

The context reading uses the latest request's prompt size divided by the session's effective context window. The cache hit rate is the share of today's prompt tokens read from cache, aggregated across local sessions. Run `make cache-check` for token counts.

The selected local chat is checked every 0.5 seconds, independently of account refreshes. Right-click for the percentage and token counts, even below the warning threshold. An idle chat keeps its last recorded reading. A dash means the selection or usage record is unavailable. Run `make context-check` to check it from Terminal.

### Agents

Right-click and open **Agents** to see the selected chat’s subagents and their descendants. The menu stays visible while any agent is working, quiet, or unknown. It disappears the next time you open the menu after all agents finish, stop, or fail. Select an agent to open its Codex thread. Hover for its last file update. Reopen the menu for a fresh snapshot.

Working means recent activity without a later recorded terminal event. After two minutes of silence, the menu shows No recent activity. A quiet agent may still be waiting for a tool or user input. Done, Stopped and Failed reflect recorded events. Unknown means insufficient evidence. This is read-only monitoring.

The desktop log’s latest main-process `ownerRoutePath=/local/<id>` identifies the chat. The read-only `state_5.sqlite` index maps it to its rollout and agent tree. These internal formats may change. With multiple windows, the last reported route may differ from the focused window.

## Early-reset announcement monitor

OpenAI sometimes resets Codex/ChatGPT quotas **earlier than the scheduled time**, and the community tracks the announcements — most notably Tibo ([@thsottiaux](https://x.com/thsottiaux)), who posts reset notices on X. UsageInsight now watches these public signals and warns you when an early reset is announced, so you can adjust your usage plan before it happens.

A confirmed upcoming reset without a specific time shows an orange hourglass alone after the quota. Select **Early reset…** to read the announcement, then **View post** for the source. Once a time is known, the final 24 hours also show the scheduled early reset in local 24-hour time (`HH:mm`). The time may be an announced deadline or estimate. At that time the indicator disappears and the app requests fresh usage. If an earlier poll observes full recovery or a usage drop with a later reset date in the same primary window, the app hides that deadline across restarts. Select the envelope row **Early reset…** to see the date, countdown and source. Hover over the menu-bar percentage for your plan, last usage update and available reset credits.

**Monitor resets** toggles announcement checks and shows source health and the last check time on hover.

Data sources (all public, no API key, no cookies):

| Source | What it provides |
| --- | --- |
| Bluesky mirrors of the watchlist accounts (`app.bsky.feed.getAuthorFeed`) | Raw posts with timestamps — default accounts are two mirrors of Tibo: `thsottiaux-mirr.selfhosted.social`, `thsottiaux-bot.eurosky.social` |
| [WillTiboReset](https://github.com/EvanProgramming/willtiboreset) (`willcodexquotareset.com/api/forecast` + committed `output/prediction.json`) | Tibo's posts, structured completed/pending reset announcements, survival-model reset probabilities, latest-reset history |
| [CodexResetMonitor](https://github.com/KyleStay/codex-reset-monitor) (`snapshot.json`) | Administrator-approved reset announcements with canonical X URLs, OpenAI status incidents |

A timed alert requires a fresh announcement (under four days old) for a reset more than one hour ahead of the scheduled reset in the active quota window. An undated alert requires an explicit commitment. It expires at the end of the announced Pacific day for today or tomorrow, or after 24 hours if no day is given. These cutoffs never appear as predicted reset times. The parser anchors today, tomorrow and explicit durations to the post time. It reads Pacific and UTC/GMT clocks, including time-only follow-ups with verified reset context. Vague deadlines such as end of day alone do not trigger a clock. The monitor refreshes every 10 minutes, is best-effort (a failing source never breaks usage display), and never uploads anything. No X API token is needed.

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

For development, open `Package.swift` in Xcode or use Swift Package Manager from Terminal. `make test` runs a dependency-free self-check for response decoding, menu-bar percentages and colors, reset date/countdown formatting, the cache-record parser, the context reader, and the announcement-detection logic, so full Xcode is not required.

## Local record data sources

The cache hit rate and the context fill are the two figures that do **not** come from the Codex app-server: its protocol reports cached tokens only per running thread, never per day or per account, so those readings come from the local rollout files under `~/.codex/sessions` (and `archived_sessions`) instead. Those directories are named by local date while records carry UTC timestamps, so day windows are taken from the parsed timestamps, and the previous day's directory is scanned too for sessions that ran past midnight. Both rollout shapes Codex has written are parsed (`token_usage_record` and the older `event_msg`/`token_count`), including collapsing the duplicate UI event that newer CLIs write alongside each durable record. The context reader reads only the tail of the selected rollout, because the last `token_count` event already carries the current numbers. Session records stay on this Mac.

## Behavior

- Refreshes usage and the cache hit rate on launch and every 30 seconds; checks reset announcements on launch and every ten minutes.
- Shows remaining capacity per quota window in green at 50% or more, orange at 20–49%, and red below 20% (each window is colored independently).
- When an early reset is announced, the title shows an orange hourglass and the menu includes **Early reset…**.
- Shows the reset date and time left together for each quota. Context is blue below 75%, orange from 75%, and red from 85%.
- Finds Codex from `CODEX_PATH`, your shell `PATH`, common install locations, and nvm installations.
- Shows all returned primary and secondary limit windows in the right-click menu.

## Troubleshooting

Gray quota numbers show the last successful reading after a failed refresh. Hover over the menu bar for its update time and the error. The next successful refresh restores the quota colors.

If the title shows `!`, hover for the error or open the menu for usage status.

- **Codex CLI was not found:** install Codex and sign in. UsageInsight retries every 30 seconds.
- **No ChatGPT usage window is available:** run `codex login` and sign in with ChatGPT. API-key-only sessions do not expose a ChatGPT plan allowance.
- **The response format changed:** update Codex first, then rebuild this app.
- **The monitor tooltip lists a source error:** the announcement sources are best-effort and independent — a single failing source is normal (e.g., a mirror account being rate-limited). The monitor retries automatically every ten minutes.
- **No hourglass:** an unconfirmed rumor, an elapsed reset or a failed quota refresh hides both the icon and the menu item. Check **Monitor resets** to enable monitoring.

## Data-source note

This app displays the ChatGPT rate-limit data returned by the local Codex app-server. It is not the OpenAI Platform Usage API, which reports API-organization activity and costs. Availability and fields can vary by ChatGPT plan and workspace.
