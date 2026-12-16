# Schedule renewals from the server's reset time

## Problem
`ccusage` rebuilds 5-hour blocks from local transcripts and floors the start to the hour.
The server does not: observed resets 16:20, 02:30, 03:00 (2026-12-15/16). The daemon pinged
at `ccusage block end + 5 min`, which can be before the real reset. An early ping that is not
rate-limited succeeds *inside the old window*, `ccusage` hour-floors it into a "new" block,
verification passes, and the daemon sleeps ~5 h having renewed nothing. Nothing is logged as an error.

## Evidence (captured 2026-12-16, not inferred)
`claude -p --output-format stream-json --verbose` (and `--output-format json`) emits a
`rate_limit_event` with `rate_limit_info.unifiedWindows.five_hour.resetsAt` (Unix epoch) and
`utilization`. Same value the status line shows. The status line is NOT needed (it only runs in
interactive sessions, so it would be stale exactly when the daemon runs unattended).
Local data cannot explain 02:30 (earliest local message in that window: 21:05:27), so no
local derivation (hour floor, 10-minute floor) is correct.

## Design
- Ping with `-p --output-format stream-json --verbose`; parse `resetsAt` (`parse_server_reset_epoch`)
  and the reply text (`extract_result_text`).
- Schedule: next ping at `resetsAt + RENEWAL_BUFFER` (60 s, changed from 300 s on request). No known window -> ping now. The ping's own
  `resetsAt` is the schedule, whether it opened a new window or joined an existing one.
- Verify: server `resetsAt - now > 60 min` (same threshold as before). Otherwise log that the ping
  joined an old window ending HH:MM; the loop re-schedules after it.
- Never skip a ping because `ccusage` shows an "active" block (the ping is cheap and returns truth).
- Fallback: if a successful ping has no `resetsAt` (older CLI / no jq), use the existing
  `ccusage` path unchanged.
- Limit-message handling (already shipped, 7757f12) stays as the path for exhausted usage.
- Dashboard: `BLOCK_END_EPOCH` in the state file now holds the server reset epoch.
- Fix "blocks expire at the top of the hour" comments (daemon, manager, CLAUDE.md).

## Tests (written first)
`test-server-reset.sh`, fixtures are verbatim captured `rate_limit_event` / `result` lines.
