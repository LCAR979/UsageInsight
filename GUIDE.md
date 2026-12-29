# Using UsageInsight

## Which percentage is which?

Click the menu bar numbers to see labels and reset times. Quota percentages show **remaining** allowance for each window. At 75% context usage, an extra number on the left shows **used** context for the selected chat. It turns red at 85%.

**Cache hit today** shows the share of prompt tokens read from cache across local sessions today. **Agents** lists subagents for the selected chat. An idle agent may still be waiting. Reopen the menu after all agents finish to clear the list.

## Data and privacy

- Quotas come from the local Codex app server. Codex handles sign-in. These figures cover ChatGPT plan limits, not API spending.
- UsageInsight reads session records in `sessions/` and `archived_sessions/` under `CODEX_HOME` (default `~/.codex`). It uses desktop logs in `~/Library/Logs/com.openai.codex/` and the read-only `state_5.sqlite` index to find the selected chat and its agents. Session records stay on your Mac.
- **Monitor resets** checks public Bluesky feeds, WillTiboReset and CodexResetMonitor every ten minutes by default. Turn it off to stop these requests. Preferences and cached announcements are stored locally. An hourglass signals an early reset announcement. Open **Early reset…** to check the source and timing.

## Troubleshooting

| Symptom | What to try |
| --- | --- |
| Gray numbers or `!` | Hover for the last update and error. Gray numbers are stale. If the CLI is missing, check `PATH` or `CODEX_PATH`. |
| No quota | Run `codex login` and choose ChatGPT. API keys alone do not provide plan limits. |
| Missing or unexpected context | Select the chat again in Codex. With several windows open, the last reported chat can differ from the focused one. A dash means no reading is available. |
| No early reset alert | Check **Monitor resets** and hover for source errors. A failed source check does not stop quota updates. |

## Build and diagnose

With Swift 5.9 or later, run `make test`, then `make build`. Open `build/UsageInsight.app`.

Run `make live-check` for account limits, `make context-check` for the selected chat, `make cache-check` for token counts or `make announcement-check` to fetch public announcements.
