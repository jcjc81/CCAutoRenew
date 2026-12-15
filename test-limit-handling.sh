#!/bin/bash
# Tests for usage-limit detection and parsing in claude-auto-renew-daemon.sh.
# Uses the verbatim message captured from the 2026-12-15 16:05 failed renewal.

PASS=0; FAIL=0
ok()   { echo "[PASS] $1"; PASS=$((PASS+1)); }
bad()  { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }

# Isolate all state files in a temp HOME (daemon derives every path from $HOME)
TMPHOME=$(mktemp -d)
trap 'rm -rf "$TMPHOME"' EXIT
export HOME="$TMPHOME"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Daemon only runs main() when executed directly, so sourcing exposes the functions
source "$SCRIPT_DIR/claude-auto-renew-daemon.sh"

REAL_MSG="You've hit your 5-hour limit · resets 4:20pm (Asia/Singapore)"
OLD_MSG="You've hit your limit · resets 4:20pm (Asia/Singapore)"
WEEKLY_MSG="You've hit your weekly limit · resets Monday 12pm (Asia/Singapore)"
OK_MSG="Hey! 👋 I'm ready to help."

# --- detection ---
for pair in "5-hour:$REAL_MSG" "plain:$OLD_MSG" "weekly:$WEEKLY_MSG"; do
    name=${pair%%:*}; msg=${pair#*:}
    if is_limit_message "$msg"; then ok "detects $name limit message"; else bad "detects $name limit message"; fi
done
if is_limit_message "$OK_MSG"; then bad "ignores normal reply"; else ok "ignores normal reply"; fi

# --- parsing: real captured message ---
now=$(date +%s)
if parse_limit_reset_epoch "$REAL_MSG"; then
    ok "parses 5-hour message"
    reset=$(( LIMIT_RESET_EPOCH - 300 ))
    local_time=$(TZ=Asia/Singapore date -d "@$reset" +%H:%M)
    [ "$local_time" = "16:20" ] && ok "reset resolves to 16:20 Asia/Singapore" || bad "reset resolves to 16:20 (got $local_time)"
    [ "$LIMIT_RESET_EPOCH" -gt "$now" ] && ok "reset epoch is in the future" || bad "reset epoch is in the future"
    [ $(( LIMIT_RESET_EPOCH - now )) -le $(( 24*3600 + 300 )) ] && ok "reset within 24h" || bad "reset within 24h"
else
    bad "parses 5-hour message"; bad "reset resolves to 16:20"; bad "reset epoch is in the future"; bad "reset within 24h"
fi

# --- parsing: weekly with day name ---
if parse_limit_reset_epoch "$WEEKLY_MSG"; then ok "parses weekly message with day name"; else bad "parses weekly message with day name"; fi

# --- non-limit text must not parse ---
if parse_limit_reset_epoch "$OK_MSG"; then bad "rejects non-limit text"; else ok "rejects non-limit text"; fi

echo; echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
