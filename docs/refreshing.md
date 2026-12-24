# Refreshing & Caching

## When data updates

OpenUsage checks enabled cards at launch, every five minutes, and when a provider is enabled.
Opening the popover does not trigger another check. The footer counts down to the next check.
Providers run in parallel. The next five-minute wait begins when the batch finishes.

- **Codex, Grok and Antigravity** check local usage records first. An automatic quota request needs
  new usage for that card and at least ten minutes since the last quota update or attempt.
  Messages during the wait are grouped into one request at the next eligible check, even if you
  stop chatting. On a first launch without a previous check, only activity in the last ten minutes
  triggers a request. A failed attempt needs new activity or a manual retry.
- **[Codex](providers/codex.md)** can use limits saved with the latest turn when the workspace
  and user match. This takes no network request. The reset count keeps its own check time.
  Only manual refresh and the refresh after using a reset request the separate reset list.
- **Ark** only runs `arkcli usage plan` on explicit refresh or connection.
- **Oh My Pi and pi** still update from local files. Other providers keep their usual schedule.
- **Manual refresh** via the footer, ⌘R, a card or `openusage --force` skips the activity and
  interval checks. A server rate limit still applies. A manual query restarts that card's interval.
- A regular [CLI read](cli.md) follows the same automatic rules. Use manual refresh to see changes
  made on another device or in a client that does not write local usage records.
- An explicit refresh (the footer, ⌘R, or a card's Refresh) also re-reads Claude accounts before it fetches. A Claude card added, removed, or switched since launch updates the menu bar in place. Pins, order, and toggles stay with the card, including a card that was removed and later returns with every metric off and every pin removed. Those choices also survive quitting and reopening while the card is absent, and the card stays off the dashboard until the account comes back. Codex account changes still apply at launch. The five-minute timer does not re-read accounts. A fetch that was already running for the previous account is dropped instead of being shown on the card that replaced it. A manual refresh that finds that fetch still running waits for it instead of treating the previous cache as a new result.
- While a provider is fetching, a small spinner appears next to its name (and one shows in the footer beside the countdown), so you can tell a refresh is in flight rather than wondering if the numbers are stale.
- With [iCloud Sync](icloud-sync.md) on, a refresh batch writes one machine-history file after the whole
  batch finishes. Manual provider refreshes write after that provider finishes, and adjacent changes are
  debounced into one write.

## Caching

Snapshots are cached on disk and load instantly at launch, so you see your last-known values immediately instead of placeholders — even before the first fetch finishes.

Claude and Codex cache entries also remember which account produced them. If you swap the account
signed in at the provider's default home between launches, the previous account's cached values are
discarded at the next launch (the card starts empty and fills on its first fetch) instead of briefly
showing the old account's limits and plan under the new login.

The app checks its cache again on launch. For activity-based cards the ten-minute limit survives
restarts and is shared with the CLI. Updating local spend, recalculating Codex prices or rolling
over to a new day does not advance the quota timestamp. A card can show local spend before its
first quota query. Other providers still refresh on launch even if their saved values are recent.

Claude, Codex, and pi spend history has a separate local-log parse cache under
`~/Library/Application Support/OpenUsage/log-scan-cache/`. It stores parsed usage events before OpenUsage
applies model-rate estimates, so pricing updates take effect without re-reading unchanged JSONL. On
relaunch, an entry is reused only when its path, size, modification time, and parser version still match.
When a supported JSONL file only grows, the scanner resumes from the last complete line and reads only
the appended bytes. A changed prefix, truncated file, incomplete appended line, or unusable parser state
falls back to a full streamed parse instead of dropping that record. Same-home cards share parsed data,
and changing one source file rewrites only that file's record. Old files leave the cache as the history
window advances, and identities unused for 35 days are removed. App writes are debounced until after
refresh; the one-shot CLI drains pending writes before it exits.

The append-only scanner is adapted from Runway (mstallone/runway, MIT). The Codex line scan checks
event markers in one pass, also adapted from Runway #45.

## When a fetch fails

Codex, Grok and Antigravity honor HTTP 429 `Retry-After` across restarts. Without a usable header
they wait ten minutes. The cooldown also applies to manual requests.

A failed refresh **never wipes your data**: the last good values stay on screen, and a small warning triangle appears next to the provider's name — hover it for the error message (e.g. "Not logged in"). The error clears on the next successful refresh.

A provider that stops responding altogether is given up on after two minutes. Its spinner stops, the
warning triangle reads "Refresh timed out after 120s", and it is tried again on a later pass — so one
stuck provider can't leave a spinner turning for the rest of the session. The wait is deliberately long:
a healthy provider on a slow network can legitimately take over a minute, and it should be reported as
slow, not as broken.

The last good normalized history is preserved too, so a temporary provider failure—or a successful
limit refresh whose local log scan is temporarily unavailable—does not remove this Mac's previous
contribution from an iCloud-combined spend total.

Rows that have never had data show "No data" rather than made-up numbers.

## Keychain access

Some logins live in your macOS Keychain, and macOS asks before OpenUsage can read them.

- Choose **Always Allow** so later refreshes stay quiet.
- Each login shows one request at a time, and OpenUsage waits for your answer.
- If you choose **Deny**, OpenUsage stops asking for that login until you refresh manually.

## Stale data

An **Outdated** tag appears after about ten minutes. Hover to see the age of the last quota
update. This is normal on idle or manual-only cards. Local spend can still change while quota
stays at its last known value. Check the warning triangle for errors or refresh manually.
