#!/bin/bash
# Summarise ~/.claude-auto-renew-windows.jsonl: how the server places 5-hour windows.
# Usage: ./window-report.sh [logfile]      (times shown in $TZ, default local)
#
# Window start is derived as reset_at - 5h (assumes 5-hour windows). For windows our ping
# opened, ping_at is the first message, so (start - ping_at) shows any snapping:
#   tracks ping time = start within 10s (message latency only) of the ping (no snapping)
#   on the hour / on a 10-minute mark = start is aligned although the ping was not
# Rows with another opener are listed but not counted: we do not know their first message.

LOG="${1:-$HOME/.claude-auto-renew-windows.jsonl}"
[ -r "$LOG" ] || { echo "No window log at $LOG" >&2; exit 1; }
command -v jq &> /dev/null || { echo "jq is required" >&2; exit 1; }

jq -r '
  def hm: strflocaltime("%a %m-%d %H:%M:%S");
  (.reset_at - 18000) as $start
  | [(.ping_at | hm), ($start | hm), (.reset_at | hm),
     (.ping_at - $start | tostring + "s"), ((.utilization // "?") | tostring), .opener] | @tsv
' "$LOG" | { printf 'PING\tSTART(est)\tRESET\tPING-START\tUTIL\tOPENER\n'; cat; } | column -t -s $'\t'

echo
jq -rs '
  map(select(.opener == "ping") | (.reset_at - 18000) as $s | {off: (.ping_at - $s), s: $s}) as $p
  | ($p | map(select((.off | fabs) <= 10)) | length) as $track
  | ($p | map(select((.off | fabs) > 10 and (.s % 3600) == 0)) | length) as $hour
  | ($p | map(select((.off | fabs) > 10 and (.s % 3600) != 0 and (.s % 600) == 0)) | length) as $ten
  | ($p | length) as $n
  | "ping-opened windows: \($n)",
    "  tracks ping time (±10s): \($track)",
    "  start on the hour: \($hour)",
    "  start on a 10-minute mark: \($ten)",
    "  other: \($n - $track - $hour - $ten)",
    "other opener (not counted): \(map(select(.opener != "ping")) | length)"
' "$LOG"
