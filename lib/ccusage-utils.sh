#!/bin/bash
# Shared library for ccusage query logic
# Used by both daemon and manager scripts

# Config file to track daemon state
DAEMON_CONFIG_FILE="$HOME/.claude-auto-renew-daemon-config"
DAEMON_STATE_FILE="$HOME/.claude-auto-renew-state"

# Seconds after the window end at which the next renewal fires. The server reset time is
# exact (resetsAt), so a small margin is enough. Shared by the daemon and the dashboard so
# the displayed renewal time matches the real one.
RENEWAL_BUFFER=60

# Window sample log: one JSON line per renewal ping (epochs and numbers only, no content).
# Used to learn how the server places 5-hour windows; read by window-report.sh.
WINDOW_LOG_FILE="$HOME/.claude-auto-renew-windows.jsonl"
# A new window whose utilization is at or below this fraction is attributed to our ping
# (the Haiku ping itself costs a little, so 0 is not expected).
WINDOW_OPENER_MAX_UTIL="0.02"

# Global variables set by get_remaining_time()
TIMING_SOURCE=""
REMAINING_SECONDS=0

# Global variable set by read_state_file()
BLOCK_END_EPOCH=""

# Get the ccusage command (ccusage, bunx, or npx)
# Returns: command name or exits with error code
get_ccusage_cmd() {
    if command -v ccusage &> /dev/null; then
        echo "ccusage"
        return 0
    elif command -v bunx &> /dev/null; then
        echo "bunx"
        return 0
    elif command -v npx &> /dev/null; then
        echo "npx"
        return 0
    else
        return 1
    fi
}

# Query ccusage and return minutes remaining in the active block
# Returns: minutes remaining via echo, or error code
# Return codes: 0=success, 1=no ccusage, 3=no active block, 4=invalid format, 5=invalid range, 7=no jq
get_minutes_until_reset() {
    local cmd=$(get_ccusage_cmd)
    if [ $? -ne 0 ]; then
        return 1  # ccusage not available
    fi

    if ! command -v jq &> /dev/null; then
        return 7  # jq not available
    fi

    local json_output
    if [ "$cmd" = "ccusage" ]; then
        json_output=$(ccusage blocks --json 2>/dev/null)
    else
        json_output=$($cmd ccusage blocks --json 2>/dev/null)
    fi

    if [ -z "$json_output" ]; then
        return 3  # No output from ccusage
    fi

    local active_block=$(echo "$json_output" | jq -r '.blocks[] | select(.isActive == true)' 2>/dev/null | head -1)

    if [ -z "$active_block" ]; then
        return 3  # No active block found
    fi

    # Try projection.remainingMinutes first (most accurate)
    local remaining_minutes=$(echo "$json_output" | jq -r '.blocks[] | select(.isActive == true) | .projection.remainingMinutes' 2>/dev/null | head -1)

    # Fall back to endTime calculation if projection not yet available
    if [ -z "$remaining_minutes" ] || [ "$remaining_minutes" = "null" ]; then
        local end_time=$(echo "$json_output" | jq -r '.blocks[] | select(.isActive == true) | .endTime' 2>/dev/null | head -1)
        if [ -n "$end_time" ] && [ "$end_time" != "null" ]; then
            local end_epoch=$(date -d "$end_time" +%s 2>/dev/null)
            local now_epoch=$(date +%s)
            remaining_minutes=$(( (end_epoch - now_epoch) / 60 ))
        else
            return 3  # No usable timing data
        fi
    fi

    if ! [[ "$remaining_minutes" =~ ^[0-9]+$ ]]; then
        return 4  # Invalid format
    fi

    if [ "$remaining_minutes" -lt 0 ] || [ "$remaining_minutes" -gt 300 ]; then
        return 5  # Invalid range
    fi

    echo "$remaining_minutes"
    return 0
}

# Get the Unix epoch timestamp when the active billing block expires
# Returns: epoch via echo
# Return codes: 0=success, 1=no ccusage, 3=no active block, 7=no jq
get_block_end_epoch() {
    local cmd=$(get_ccusage_cmd)
    if [ $? -ne 0 ]; then
        return 1  # ccusage not available
    fi

    if ! command -v jq &> /dev/null; then
        return 7  # jq not available
    fi

    local json_output
    if [ "$cmd" = "ccusage" ]; then
        json_output=$(ccusage blocks --json 2>/dev/null)
    else
        json_output=$($cmd ccusage blocks --json 2>/dev/null)
    fi

    if [ -z "$json_output" ]; then
        return 3  # No output
    fi

    local end_time=$(echo "$json_output" | jq -r '.blocks[] | select(.isActive == true) | .endTime' 2>/dev/null | head -1)

    if [ -z "$end_time" ] || [ "$end_time" = "null" ]; then
        return 3  # No active block
    fi

    local end_epoch=$(date -d "$end_time" +%s 2>/dev/null)
    if [ -z "$end_epoch" ]; then
        return 3  # Could not parse time
    fi

    echo "$end_epoch"
    return 0
}

# Query ccusage for remaining time in the active block.
# Sets: TIMING_SOURCE and REMAINING_SECONDS globals
# Returns: 0 on success, 1 if no data available
get_remaining_time() {
    local minutes=$(get_minutes_until_reset 2>/dev/null)
    local ret=$?
    if [ $ret -eq 0 ] && [ -n "$minutes" ]; then
        TIMING_SOURCE="ccusage"
        REMAINING_SECONDS=$((minutes * 60))
        return 0
    fi

    TIMING_SOURCE="none"
    REMAINING_SECONDS=0
    return 1
}

# Verify that an active Claude session exists with sufficient time remaining
# Returns: 0 if verified active (>60 min via ccusage), 1 otherwise
# Sets: TIMING_SOURCE and REMAINING_SECONDS globals
verify_session_active() {
    get_remaining_time
    local ret=$?

    if [ $ret -ne 0 ]; then
        return 1  # No timing available
    fi

    if [ "$TIMING_SOURCE" != "ccusage" ]; then
        return 2  # Not API-verified
    fi

    local minutes=$((REMAINING_SECONDS / 60))

    if [ "$minutes" -le 60 ]; then
        return 3  # Not enough time remaining
    fi

    return 0
}

# --- Server-reported window (authoritative) -------------------------------------
# `claude -p --output-format stream-json --verbose` emits a rate_limit_event whose
# rate_limit_info.unifiedWindows.five_hour.resetsAt is the SERVER's 5-hour reset time
# (Unix epoch). ccusage cannot reproduce it: it floors block starts to the hour, the
# server does not (observed resets 16:20, 02:30, 03:00).

# Run a jq filter over claude's JSON output (stream-json lines or a single JSON value).
# Non-JSON lines (warnings merged from stderr) are dropped on retry so they cannot
# hide the events. Prints jq output; returns 1 if jq is missing or nothing was produced.
_claude_json_query() {
    local filter="$1" input="$2" out
    command -v jq &> /dev/null || return 1
    out=$(printf '%s\n' "$input" | jq -r "$filter" 2>/dev/null)
    if [ -z "$out" ]; then
        out=$(printf '%s\n' "$input" | grep -E '^[[{]' | jq -r "$filter" 2>/dev/null)
    fi
    [ -n "$out" ] || return 1
    printf '%s\n' "$out"
}

# Print the five_hour resetsAt epoch found in claude's JSON output (last one wins).
# Returns: 0 and prints epoch, 1 if absent.
parse_server_reset_epoch() {
    local epoch
    epoch=$(_claude_json_query '.. | objects | (.unifiedWindows.five_hour.resetsAt? // (select(.rateLimitType? == "five_hour") | .resetsAt?)) | select(. != null)' "$1" | tail -1)
    [ -n "$epoch" ] || return 1
    printf '%s\n' "$epoch"
}

# Print the five_hour utilization (a FRACTION: 0.03 = 3%) from claude's JSON output.
parse_server_utilization() {
    local util
    util=$(_claude_json_query '.. | objects | .unifiedWindows.five_hour.utilization? | select(. != null)' "$1" | tail -1)
    [ -n "$util" ] || return 1
    printf '%s\n' "$util"
}

# Append one sample to WINDOW_LOG_FILE. Args: ping_at reset_at [utilization]
# opener: ping    = window changed after the previous one ended, at low utilization
#                   (our ping was most likely its first message)
#         other   = window changed after the previous one ended, but already used
#         same    = same window as the previous sample
#         unknown = first sample, missing utilization, or a change before the previous end
# Returns: 0 written (or jq missing: silently skipped), 1 invalid input.
log_window_sample() {
    local ping_at="$1" reset_at="$2" util="${3:-}"
    [[ "$ping_at" =~ ^[0-9]+$ ]] && [[ "$reset_at" =~ ^[0-9]+$ ]] || return 1
    command -v jq &> /dev/null || return 0
    [[ "$util" =~ ^[0-9]*\.?[0-9]+$ ]] || util=null

    local prev=null
    if [ -s "$WINDOW_LOG_FILE" ]; then
        prev=$(tail -n 1 "$WINDOW_LOG_FILE" | jq -r '.reset_at // "null"' 2>/dev/null)
        [[ "$prev" =~ ^[0-9]+$ ]] || prev=null
    fi

    local opener=unknown
    if [ "$prev" != null ]; then
        if [ "$reset_at" = "$prev" ]; then
            opener=same
        elif [ "$prev" -le "$ping_at" ] && [ "$util" != null ]; then
            if awk -v u="$util" -v m="$WINDOW_OPENER_MAX_UTIL" 'BEGIN{exit !(u+0 <= m+0)}'; then
                opener=ping
            else
                opener=other
            fi
        fi
    fi

    ( umask 077
      jq -nc --argjson ping_at "$ping_at" --argjson reset_at "$reset_at" \
             --argjson utilization "$util" --argjson prev_reset_at "$prev" --arg opener "$opener" \
             '{ping_at:$ping_at,reset_at:$reset_at,utilization:$utilization,prev_reset_at:$prev_reset_at,opener:$opener}' \
             >> "$WINDOW_LOG_FILE" )
}

# Print the assistant's reply text from claude's JSON output. Plain (non-JSON) output is
# returned as is. JSON with no result event (e.g. killed by timeout) is NOT dumped raw: the
# init event carries paths and session details that must not land in the log, so print a
# one-line summary plus any plain-text lines (stderr warnings such as "Not logged in").
extract_result_text() {
    local text
    text=$(_claude_json_query '.. | objects | select(.type? == "result") | .result // empty' "$1")
    if [ -n "$text" ]; then
        printf '%s\n' "$text"
    elif printf '%s\n' "$1" | grep -qE '^[[{]'; then
        local types
        types=$(_claude_json_query '.. | objects | .type? // empty' "$1" | sort -u | paste -sd, -)
        printf '(no result event in claude output; event types: %s)\n' "${types:-unparseable}"
        printf '%s\n' "$1" | grep -vE '^[[{]' | grep -v '^[[:space:]]*$'
    else
        printf '%s\n' "$1"
    fi
}

# A reset epoch is plausible if numeric, in the future, and within 5h15m of now.
# Args: epoch now
server_reset_is_plausible() {
    local epoch="$1" now="$2"
    [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
    [ "$epoch" -gt "$now" ] || return 1
    [ $(( epoch - now )) -le 18900 ] || return 1
    return 0
}

# A renewal counts only if the server window has >60 min left (same threshold as the
# ccusage check). Less means the ping joined an old window that is about to end.
# Args: reset_epoch now
verify_server_window() {
    local reset="$1" now="$2"
    [ $(( reset - now )) -gt 3600 ]
}

# Write block end epoch to state file (read by dashboard)
write_state_file() {
    local end_epoch="$1"
    echo "BLOCK_END_EPOCH=$end_epoch" > "$DAEMON_STATE_FILE"
}

# Read state file into BLOCK_END_EPOCH global
# Returns: 0 on success, 1 if unavailable
read_state_file() {
    BLOCK_END_EPOCH=""
    if [ ! -f "$DAEMON_STATE_FILE" ]; then
        return 1
    fi
    local val
    val=$(grep "^BLOCK_END_EPOCH=" "$DAEMON_STATE_FILE" 2>/dev/null | cut -d= -f2)
    if [ -z "$val" ]; then
        return 1
    fi
    BLOCK_END_EPOCH="$val"
    return 0
}

# Clear state file (called on daemon shutdown)
clear_state_file() {
    rm -f "$DAEMON_STATE_FILE"
}

# Save daemon PID to config file (called on daemon startup)
save_daemon_config() {
    cat > "$DAEMON_CONFIG_FILE" <<EOF
# Auto-generated daemon config
# Created: $(date)
DAEMON_PID=$$
EOF
    chmod 600 "$DAEMON_CONFIG_FILE"
}

# Clear daemon configuration (called on daemon shutdown)
clear_daemon_config() {
    rm -f "$DAEMON_CONFIG_FILE"
}
