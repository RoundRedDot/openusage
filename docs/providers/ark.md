# Ark

Tracks [Volcengine Ark](https://www.volcengine.com/product/ark) Coding Plan and Agent Plan quotas
for the account `arkcli` is logged into.

## What it tracks

| Metric | Meaning |
|---|---|
| Coding Session | Coding Plan session window, as a percentage |
| Coding Weekly | Coding Plan weekly window, as a percentage |
| Coding Monthly | Coding Plan monthly window, as a percentage |
| Agent 5h | Agent Plan 5-hour window, AFP used and total |
| Agent Weekly | Agent Plan weekly window, AFP used and total |
| Agent Monthly | Agent Plan monthly window, AFP used and total |

Coding Session and Agent 5h stay above the fold and are the two menu-bar stars. The weekly and
monthly rows start under the card's caret. A window the snapshot does not include reads **No data**.

Coding Plan's quota API returns percentages only. OpenUsage does not turn those into request counts.
Agent Plan rows show AFP used and total when the snapshot includes both numbers. A window that only
includes a percentage stays a percentage. Reset times are the quota window's next refresh, not the
subscription's end date.

When both a personal plan and a team seat are present, the meters show the personal plan. A team
seat fills the same meters only when that product has no personal windows. The plan name lists each
subscribed tier, for example `Coding Pro · Agent Medium`.

## Where credentials come from

OpenUsage runs `arkcli usage plan`. That command reads the arkcli login already on this Mac
(`arkcli auth login`, stored under `~/.arkcli`). It does not read the plan's inference API key, and
it does not estimate usage from coding-agent logs. A menu-bar app does not inherit a terminal
`PATH`, so OpenUsage looks for the binary in `ARKCLI`, `~/.local/share/npm-global/bin/arkcli`,
Homebrew, `/usr/local/bin`, the app's `PATH`, and then the login shell's `PATH`.

The login check only looks for an identity directory under `~/.arkcli/identities`. It does not open
token files.

## Setup

1. Install [arkcli](https://github.com/volcengine/ark-cli) and log in:

```bash
arkcli auth login
```

2. Subscribe to a Coding Plan, an Agent Plan, or both in the Volcengine console.
3. Refresh Ark manually to load its quotas. Background checks do not run `arkcli`. Coding Session and Agent 5h are starred by default on a fresh
   layout; an existing layout keeps its own stars until you reset that provider.

## Under the hood

`arkcli usage plan` returns one JSON snapshot for every subscribed SKU. Coding Plan windows are
`session`, `weekly`, and `monthly`. Agent Plan windows are `5h`, `weekly`, and `monthly`. One
product failing does not hide the other; the card keeps the windows it could read and shows a short
warning for the bucket that failed.

## Troubleshooting

- **"arkcli is not installed"** — install arkcli, or set `ARKCLI` to the absolute path of the binary.
- **"Not logged in to arkcli"** — run `arkcli auth login`. An empty `~/.arkcli/identities` directory
  is treated as logged out.
- **"No Ark Coding Plan or Agent Plan"** — arkcli is logged in, and neither plan is subscribed.
- **"arkcli usage plan failed"** — the command exited non-zero. Run it in a terminal to see why.
- **"arkcli usage plan timed out"** — the command did not finish. Check the network and try again.
- **Meters show "No data"** — that plan is not in the snapshot, or the subscribed plan returned no
  windows. The other plan's meters still update.
