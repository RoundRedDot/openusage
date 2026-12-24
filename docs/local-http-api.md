# Local HTTP API

OpenUsage exposes an HTTP API on the loopback interface so other local apps can consume the same usage data shown in the menu bar. Usage reads are `GET`. The only write is `POST /v1/refresh`, and it is for the `openusage --force` command, not for browsers.

**Base URL:** `http://127.0.0.1:6736`

The server starts automatically with the app. If the port is already in use, the feature is silently disabled for that session.

## Routes

### `GET /v1/limits`

Returns a machine-facing envelope for all **enabled** providers. Providers and resources are keyed by
stable IDs; values are raw scalars with explicit units. This is the preferred route for new integrations
and the exact format printed by the `openusage` CLI.

### `GET /v1/limits/:id`

Returns the same envelope containing every provider the ID names. It works for disabled providers too.
Matching is plain string comparison: an exact provider ID names that provider, and a family ID
(`claude`, `codex`) names every account card of that family — with one account that's exactly the one
card. There is no aliasing or "pick the right account" logic; the same request always names the same
providers.

- **200 OK** — limits envelope with every matched provider that has data (an `errors` entry appears
  when a refresh failed; a matched provider with no data yet simply has no entry).
- **404 Not Found** — the ID names no known provider and no family.

### `GET /v1/usage`

Returns the legacy UI-oriented snapshots for all **enabled** providers, in your dashboard order. Existing
consumers remain supported while this route is deprecated; new consumers should use `/v1/limits`.

Both routes read the same rendered provider snapshots. When iCloud Sync is on, that means they both see
the same iCloud-combined usage as the dashboard; `/v1/usage` returns the old UI-oriented shape, while
`/v1/limits` projects the data into stable resource IDs and raw scalar values.

- **200 OK** — JSON array (may be empty `[]` if nothing has been fetched yet).

### `GET /v1/usage/:id`

Returns the latest snapshots for every provider the ID names (same matching as `/v1/limits/:id`).
Works for disabled providers too.

- **200 OK** — JSON array, one snapshot per matched provider that has one (`[]` when none do yet).
- **404 Not Found** — the ID names no known provider and no family.

> **Breaking change:** this route previously returned a single JSON object and `204` when the
> provider had no snapshot. It now always returns an array, so the shape stays identical whether an
> ID names one provider or a whole account family.

### `POST /v1/refresh` and `POST /v1/refresh/:id`

Tells the running menu-bar app to re-read Claude accounts, then force-refresh. Codex accounts are
not re-read. With no `:id`, it refreshes every enabled card plus any enabled card whose account
binding just changed. `:id` uses the same matching as `GET /v1/limits/:id` and refreshes those cards
even when they are turned off, plus any other enabled card whose binding changed. Those fetches run
together. The response is the limits envelope from `GET /v1/limits` or `GET /v1/limits/:id` only
after every target has finished a fetch.

The request is accepted only with the header `X-OpenUsage-Refresh: 1`. Anything else on that path,
including `GET` and `OPTIONS`, is **405**. The header is not in `Access-Control-Allow-Headers`, and
`POST` is not in `Access-Control-Allow-Methods`, so a browser page cannot call it. This route is not
a general API.

- **200 OK** — limits envelope after each target finished. A provider that failed the fetch is a finished attempt: its error is in the envelope, and a last-good snapshot can remain.
- **404 Not Found** — `:id` names no known provider and no family. Nothing is refreshed.
- **405 Method Not Allowed** — the path was used without the header, or with another method.
- **503** `refresh_incomplete` — a target did not finish a fresh fetch, so the previous cache is not returned as a new result. The connection cap uses the same status with `server_busy`.

A client that reaches this process and then times out, or that receives 5xx or any status other than 200 or 404, must report that failure. It must not start its own refresh.

### Everything else

Methods other than `GET`/`OPTIONS` return **405**; unknown routes return **404**. When the server is already handling its maximum of 16 concurrent connections, requests get **503** — back off and retry.

## Limits response shape

```jsonc
{
  "schema": "openusage.limits.v1",
  "generatedAt": "2026-07-13T01:40:00.000Z",
  "providers": {
    "codex": {
      "displayName": "Codex",
      "plan": "Pro 200",
      "fetchedAt": "2026-07-13T01:39:30.000Z",
      "expiresAt": "2026-07-13T01:44:30.000Z",
      "stale": false,
      "resources": {
        "session": {
          "kind": "consumption",
          "unit": "percent",
          "used": 42,
          "limit": 100,
          "remaining": 58,
          "utilization": 0.42,
          "resetsAt": "2026-07-13T06:00:00.000Z",
          "windowSeconds": 18000
        },
        "credits": {
          "kind": "balance",
          "unit": "credits",
          "available": 821
        }
      }
    }
  },
  "errors": []
}
```

`kind` is `consumption` (`used`) or `balance` (`available`). Bounded consumption also carries `limit`,
`remaining`, and a 0–1 `utilization`. Reset, window, expiry-list, and `estimated` fields appear only when
the provider supplies that meaning. A provider or resource with no current value is omitted rather than
invented as zero. `expiresAt` is always `fetchedAt` plus the same five-minute freshness interval used by
the app and CLI. `stale` says whether that instant has passed. Local spend updates do not renew
quota. Cards waiting for their first quota query are omitted from `/v1/limits`. Refresh failures appear in `errors` as
`{"providerId":"…","message":"…"}` while a last-good provider snapshot remains available.
For Codex, the provider's `fetchedAt` can be the time of a verified local turn.
`resources.rateLimitResets.fetchedAt` records when the reset count was checked online.
It can be older than the provider timestamp. The CLI returns the same fields.

For bounded progress resources, `unit` follows the provider's live metric format. For example, Cursor
`totalUsage` is `percent` on percentage-based plans, `requests` on request-based Enterprise plans, and
`usd` when Cursor reports a dollar pool. Copilot `premiumCredits` is `percent` on paid plans and a
`credits` count on org-managed seats that only report personal `credits_used`. OpenCode `session`,
`weekly`, and `monthly` are `percent`. An untouched OpenCode `session` omits `resetsAt`; the field appears
with the anchored reset instant after the first model call starts the rolling window, even while `used`
is still 0 because OpenCode reports whole percentages. Ark `codingSession`, `codingWeekly`, and
`codingMonthly` are `percent`. `agentFiveHour`, `agentWeekly`, and `agentMonthly` are AFP counts when
the snapshot includes used and total, and `percent` when a window only includes a percentage.

### Public resources

| Provider | Resource keys |
| --- | --- |
| Claude | `session`, `weekly`, `sonnet`, `fable`, `extraUsage`, `rateLimitResets` |
| Codex | `session`, `weekly`, `spark`, `sparkWeekly`, `credits`, `creditValue`, `rateLimitResets` |
| Cursor | `totalUsage`, `grokBot`, `autoUsage`, `apiUsage`, `onDemand`, `requests`, `credits` |
| Antigravity | `geminiSession`, `geminiWeekly`, `argonWeekly`, `nonGeminiSession`, `nonGeminiWeekly` |
| Ark | `codingSession`, `codingWeekly`, `codingMonthly`, `agentFiveHour`, `agentWeekly`, `agentMonthly` |
| Copilot | `premiumCredits`, `extraUsage`, `orgCredits`, `orgSpend`, `chat`, `completions` |
| Devin | `daily`, `weekly`, `extraUsageBalance` |
| Grok | `weekly` |
| Ollama | `session`, `weekly`, `monthly` |
| OpenCode | `session`, `weekly`, `monthly` |
| OpenRouter | `credits`, `balance`, `keyLimit` |
| Pi | _none_ — pi has no account quota, only spend history |
| Z.ai | `session`, `weekly`, `webSearches` |

Charts, colors, subtitles, formatted badges, layout state, and historical spend periods stay out of this
contract. Codex's combined Credits UI row becomes two scalar resources: `credits` and `creditValue`.
Antigravity's `argonWeekly` reports the separate Gemini 4 Argon weekly quota when the account exposes
it. It is omitted when unavailable, including on older endpoints and accounts without that quota.

## Legacy usage response shape

```jsonc
{
  "providerId": "claude",
  "displayName": "Claude",
  "plan": "Team 5x",
  "lines": [
    {
      "type": "progress",
      "label": "Session",
      "used": 42.0,
      "limit": 100.0,
      "format": { "kind": "percent" },          // or "dollars", or "count" (+ "suffix")
      "resetsAt": "2026-03-26T13:00:00.161Z",   // optional
      "periodDurationMs": 18000000,             // optional
      "color": null
    },
    {
      "type": "text",
      "label": "Today",
      "value": "$5.17 · 9.2M tokens",
      "color": null,
      "subtitle": null
    },
    {
      "type": "badge",
      "label": "Pay as you go",
      "text": "2500 cap",
      "color": "#22c55e",
      "subtitle": null
    },
    {
      "type": "barChart",
      "label": "Usage Trend",
      "points": [
        { "label": "Mar 25", "value": 1200000.0, "valueLabel": "1.2M tokens" },
        { "label": "Mar 26", "value": 2400000.0, "valueLabel": "2.4M tokens" }
      ],
      "note": "Estimated from local Claude logs at API rates.",
      "color": null
    }
  ],
  "fetchedAt": "2026-03-26T11:16:29.000Z"
}
```

Line types are `progress`, `text`, `badge`, and `barChart`. A `barChart` line carries a `points` array — one `{ label, value, valueLabel? }` per day, oldest first — plus an optional `note`; `value` is the day's token count, `valueLabel` its pre-formatted readout, and `label` a localized month/day (e.g. "Mar 25"). `fetchedAt` is the time of the snapshot (ISO 8601). The Codex `Rate Limit Resets` line can carry its own `fetchedAt` for the last online check.

The in-app model breakdown shown when hovering spend rows is not included in this API yet. Spend rows continue to serialize as the same `text` lines so existing local integrations keep their current shape.

## Errors

```json
{ "error": "provider_not_found" }
```

Codes: `provider_not_found`, `not_found`, `method_not_allowed`, `server_busy`.

## CORS and privacy

All responses include permissive CORS headers (`Access-Control-Allow-Origin: *`, methods `GET, OPTIONS`). `OPTIONS` requests return **204** for preflight.

The server only listens on the loopback interface (`127.0.0.1`), so it is not reachable from other machines on your network. Because the CORS header is permissive, though, a web page open in your browser can read your usage snapshots from this API while the app is running. The data exposed is the same usage numbers shown in the menu bar — no credentials or tokens are ever served. This matches the original app's behavior so existing integrations keep working.

## Caching behavior

The API serves whatever the app is showing: only successful fetches replace data, so a failed refresh never blanks the API — you keep getting the last good snapshot. See [Refreshing & caching](refreshing.md).
