#!/bin/bash

# Claude Auto-Renewal Daemon - Continuous Running Script
# Runs continuously in the background, checking for renewal windows

LOG_FILE="$HOME/.claude-auto-renew-daemon.log"
PID_FILE="$HOME/.claude-auto-renew-daemon.pid"
LAST_ACTIVITY_FILE="$HOME/.claude-last-activity"
START_TIME_FILE="$HOME/.claude-auto-renew-start-time"
STOP_TIME_FILE="$HOME/.claude-auto-renew-stop-time"
MESSAGE_FILE="$HOME/.claude-auto-renew-message"
SLEEP_PID=""  # Track background sleep process for graceful shutdown
RENEWAL_MODEL="claude-haiku-4-5-20251001"
RENEW_ON_START_FILE="$HOME/.claude-auto-renew-renew-on-start"
LIMIT_RESET_FILE="$HOME/.claude-auto-renew-limit-reset"
LIMIT_RESET_EPOCH=0
# Server-reported end of the current 5-hour window (epoch), from the renewal ping's own
# rate_limit_event. SERVER_RESET_SUPPORTED: unknown | true | false (false = a successful
# ping carried no resetsAt, so fall back to ccusage scheduling).
SERVER_RESET_EPOCH=""
SERVER_RESET_SUPPORTED="unknown"
MIN_PING_INTERVAL=300   # never ping more often than this (guards against a tight loop)
LAST_PING_EPOCH=0
FORCE_RENEW=false  # when true, next loop iteration renews without consulting ccusage blocks

# Load shared library
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/ccusage-utils.sh"

# Function to log messages
log_message() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

# Log detailed verification status
log_verification_status() {
    local verify_ret=$1
    local minutes=$((REMAINING_SECONDS / 60))
    local hours=$((minutes / 60))
    local mins=$((minutes % 60))

    case $verify_ret in
        0)
            log_message "✅ VERIFIED: Active session with $minutes min (${hours}h ${mins}m) remaining"
            log_message "   Source: $TIMING_SOURCE (API-verified)"
            ;;
        1)
            log_message "❌ FAILED: No timing data available from ccusage"
            ;;
        2)
            log_message "❌ FAILED: Timing source not API-verified"
            log_message "   Source: $TIMING_SOURCE | Remaining: $minutes min"
            ;;
        3)
            log_message "❌ FAILED: Not enough time remaining (≤60 min)"
            log_message "   Source: $TIMING_SOURCE | Remaining: $minutes min"
            ;;
    esac
}

# Function to handle shutdown
cleanup() {
    log_message "Daemon shutting down..."

    # Kill the background sleep process if it's running
    if [ -n "$SLEEP_PID" ] && kill -0 "$SLEEP_PID" 2>/dev/null; then
        kill "$SLEEP_PID" 2>/dev/null
        wait "$SLEEP_PID" 2>/dev/null  # Clean up zombie process
    fi

    # Clear daemon config and state files
    clear_daemon_config
    clear_state_file

    rm -f "$PID_FILE"
    rm -f "$RENEW_ON_START_FILE"
    rm -f "$LIMIT_RESET_FILE"
    exit 0
}

# Set up signal handlers
trap cleanup SIGTERM SIGINT

# Function to check if we're in the active monitoring window
is_monitoring_active() {
    local current_epoch=$(date +%s)
    local start_epoch=""
    local stop_epoch=""
    
    if [ -f "$START_TIME_FILE" ]; then
        start_epoch=$(cat "$START_TIME_FILE")
    fi
    
    if [ -f "$STOP_TIME_FILE" ]; then
        stop_epoch=$(cat "$STOP_TIME_FILE")
    fi
    
    # If no start time set, always active (unless stop time is set and passed)
    if [ -z "$start_epoch" ]; then
        if [ -n "$stop_epoch" ] && [ "$current_epoch" -ge "$stop_epoch" ]; then
            return 1  # Past stop time
        else
            return 0  # Active
        fi
    fi
    
    # Check if we're before start time
    if [ "$current_epoch" -lt "$start_epoch" ]; then
        return 1  # Before start time
    fi
    
    # Check if we're past stop time
    if [ -n "$stop_epoch" ] && [ "$current_epoch" -ge "$stop_epoch" ]; then
        return 1  # Past stop time
    fi
    
    return 0  # In active window
}

# Function to check if we should schedule next day restart
should_restart_tomorrow() {
    if [ ! -f "$START_TIME_FILE" ] || [ ! -f "$STOP_TIME_FILE" ]; then
        return 1  # No scheduling needed
    fi
    
    local current_epoch=$(date +%s)
    local stop_epoch=$(cat "$STOP_TIME_FILE")
    
    # Check if we've passed stop time
    if [ "$current_epoch" -ge "$stop_epoch" ]; then
        return 0  # Should restart tomorrow
    fi
    
    return 1  # Not yet time
}

# Function to schedule restart for next day
schedule_next_day_restart() {
    if [ ! -f "$START_TIME_FILE" ]; then
        return 1
    fi
    
    local start_epoch=$(cat "$START_TIME_FILE")
    local stop_epoch=""
    
    if [ -f "$STOP_TIME_FILE" ]; then
        stop_epoch=$(cat "$STOP_TIME_FILE")
    fi
    
    # Calculate tomorrow's start time
    local next_start=$((start_epoch + 86400))
    local next_stop=""
    
    if [ -n "$stop_epoch" ]; then
        next_stop=$((stop_epoch + 86400))
    fi
    
    # Update the time files for tomorrow
    echo "$next_start" > "$START_TIME_FILE"
    if [ -n "$next_stop" ]; then
        echo "$next_stop" > "$STOP_TIME_FILE"
    fi
    
    # Remove activation marker so it gets recreated tomorrow
    rm -f "${START_TIME_FILE}.activated" 2>/dev/null
    
    log_message "🔄 Scheduled restart for tomorrow at $(date -d "@$next_start" 2>/dev/null || date -r "$next_start")"
    
    return 0
}

# Function to get time until start
get_time_until_start() {
    if [ ! -f "$START_TIME_FILE" ]; then
        echo "0"
        return
    fi
    
    local start_epoch=$(cat "$START_TIME_FILE")
    local current_epoch=$(date +%s)
    local diff=$((start_epoch - current_epoch))
    
    if [ "$diff" -le 0 ]; then
        echo "0"
    else
        echo "$diff"
    fi
}

# True if text is Claude's usage-limit refusal. Wording varies by limit type:
# "hit your limit", "hit your 5-hour limit", "hit your weekly limit".
is_limit_message() {
    echo "$1" | grep -qiE "hit your .*limit"
}

# Parse the limit reset time from Claude's "hit your ... limit" output.
# Sets LIMIT_RESET_EPOCH to RENEWAL_BUFFER seconds past the detected reset time.
# Returns: 0 on success, 1 if message not found or time unparseable.
parse_limit_reset_epoch() {
    local output="$1"
    LIMIT_RESET_EPOCH=0

    if ! is_limit_message "$output"; then
        return 1
    fi

    # Extract: "resets Monday 12pm (Asia/Singapore)" → reset_str="Monday 12pm", timezone="Asia/Singapore"
    local reset_str
    # The comma in "Dec 22, 7am" is dropped: GNU date rejects it
    reset_str=$(echo "$output" | grep -oi 'resets [^(]*' | sed 's/resets //' | tr -d ',' | xargs)
    local timezone
    timezone=$(echo "$output" | grep -oP '(?<=\()[^)]+(?=\))' | head -1)

    [ -z "$reset_str" ] && return 1
    [ -z "$timezone" ] && timezone="UTC"

    local now
    now=$(date +%s)
    local reset_epoch=0

    # Try candidate interpretations in order; take first that resolves to a future time.
    local candidates=("$reset_str" "next $reset_str" "tomorrow $reset_str")
    local latest=0   # reject a candidate later than this epoch (0 = no cap)
    local month_day='^((jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]* +[0-9]{1,2}) +(.+)$'
    if [[ "${reset_str,,}" =~ $month_day ]]; then
        # "Jan 2 7am": try this year, then next year (a December message can name January).
        # "next"/"tomorrow" do not apply to a calendar date. The cap stops a date that has
        # just passed from becoming a year-long sleep; dated resets are at most weekly.
        local date_part="${BASH_REMATCH[1]}" time_part="${BASH_REMATCH[3]}" year
        year=$(TZ="$timezone" date -d "@$now" +%Y)
        candidates=("$date_part $year $time_part" "$date_part $((year + 1)) $time_part")
        latest=$(( now + 8 * 86400 ))
    fi
    for candidate in "${candidates[@]}"; do
        local epoch
        epoch=$(TZ="$timezone" date -d "$candidate" +%s 2>/dev/null)
        if [ -n "$epoch" ] && [ "$epoch" -gt "$now" ] && { [ "$latest" -eq 0 ] || [ "$epoch" -le "$latest" ]; }; then
            reset_epoch=$epoch
            break
        fi
    done

    if [ "$reset_epoch" -eq 0 ]; then
        return 1
    fi

    LIMIT_RESET_EPOCH=$(( reset_epoch + RENEWAL_BUFFER ))
    return 0
}

# Function to start Claude session
start_claude_session() {
    # Safety net: whatever the scheduler decides, never ping faster than MIN_PING_INTERVAL
    local since_last=$(( $(date +%s) - LAST_PING_EPOCH ))
    if [ "$since_last" -lt "$MIN_PING_INTERVAL" ]; then
        local pause=$(( MIN_PING_INTERVAL - since_last ))
        log_message "Last ping was ${since_last}s ago — waiting ${pause}s (minimum interval ${MIN_PING_INTERVAL}s)"
        sleep "$pause" &
        SLEEP_PID=$!
        wait "$SLEEP_PID" 2>/dev/null
        SLEEP_PID=""
    fi
    LAST_PING_EPOCH=$(date +%s)

    log_message "Starting Claude session for renewal (model: $RENEWAL_MODEL)..."
    
    if ! command -v claude &> /dev/null; then
        log_message "ERROR: claude command not found"
        return 1
    fi
    
    # Check if custom message is available
    local selected_message=""
    
    if [ -f "$MESSAGE_FILE" ]; then
        # Use custom message
        selected_message=$(cat "$MESSAGE_FILE")
        log_message "Using custom message: \"$selected_message\""
    else
        # Define an array of predefined messages
        local messages=("hi" "hello" "hey there" "good day" "greetings" "howdy" "what's up" "salutations")
        
        # Randomly select a message from the array
        local random_index=$((RANDOM % ${#messages[@]}))
        selected_message="${messages[$random_index]}"
    fi
    
    # Ephemeral session: send message and let it close naturally (EOF on pipe).
    # Output is captured (not piped raw) so we can detect limit messages and log cleanly.
    # Unset CLAUDECODE to allow renewal from within an existing Claude session.
    local output
    # -p + stream-json emits a rate_limit_event carrying the server's real reset time.
    local raw_output ping_sent
    ping_sent=$(date +%s)
    raw_output=$(unset CLAUDECODE; echo "$selected_message" | timeout 30 claude --model "$RENEWAL_MODEL" -p --output-format stream-json --verbose 2>&1)
    local result=$?
    output=$(extract_result_text "$raw_output")

    # Record the server's window end (only if plausible); an implausible value is ignored
    local server_epoch
    SERVER_RESET_EPOCH=""
    if server_epoch=$(parse_server_reset_epoch "$raw_output") && server_reset_is_plausible "$server_epoch" "$(date +%s)"; then
        SERVER_RESET_EPOCH="$server_epoch"
        SERVER_RESET_SUPPORTED="true"
        log_window_sample "$ping_sent" "$server_epoch" "$(parse_server_utilization "$raw_output")" || true
    fi

    # Log each output line with a timestamp prefix
    while IFS= read -r line; do
        [ -n "$line" ] && log_message "  claude: $line"
    done <<< "$output"

    # Detect usage limit (daily or weekly — same message format from Claude)
    # -p mode's limit-hit shape is unverified: also check the raw stream if the reply text lacks it
    local limit_text="$output"
    if ! is_limit_message "$output" && is_limit_message "$raw_output"; then
        limit_text="$raw_output"
    fi
    if is_limit_message "$limit_text"; then
        log_message "⚠️  Usage limit hit"
        if parse_limit_reset_epoch "$limit_text"; then
            local reset_display
            reset_display=$(date -d "@$LIMIT_RESET_EPOCH" '+%Y-%m-%d %H:%M' 2>/dev/null)
            log_message "   Limit resets at: $reset_display — renewal scheduled for ${RENEWAL_BUFFER}s after"
            echo "$LIMIT_RESET_EPOCH" > "$LIMIT_RESET_FILE"
        else
            log_message "   Could not parse reset time — will retry in 1 hour"
            LIMIT_RESET_EPOCH=$(( $(date +%s) + 3600 ))
            echo "$LIMIT_RESET_EPOCH" > "$LIMIT_RESET_FILE"
        fi
        return 2
    fi

    if [ $result -eq 0 ] || [ $result -eq 124 ]; then  # 124 is timeout exit code
        log_message "Claude session process completed with message: $selected_message"
        # A successful ping with no usable resetsAt means the server time is unavailable right
        # now (CLI change, no jq): use ccusage. A later ping that carries it switches back.
        if [ -z "$SERVER_RESET_EPOCH" ]; then
            SERVER_RESET_SUPPORTED="false"
            log_message "⚠️  No server reset time in claude output — falling back to ccusage scheduling"
        fi
        # Note: activity file updated only after verification
        return 0
    else
        log_message "ERROR: Failed to start Claude session"
        return 1
    fi
}

# Determine the target epoch for the next renewal.
# Preferred: RENEWAL_BUFFER seconds past the SERVER-reported window end (SERVER_RESET_EPOCH, from the
# last ping). The server does not align windows to the hour (resets seen at 16:20, 02:30,
# 03:00), so ccusage's hour-floored block end can be wrong by up to an hour.
# Fallback (SERVER_RESET_SUPPORTED=false): ccusage block end + RENEWAL_BUFFER, retrying every
# 5 minutes if ccusage is unavailable.
# Returns: target epoch via echo, or 0 if no known window (renew immediately)
get_renewal_target_epoch() {
    if [ "$SERVER_RESET_SUPPORTED" != "false" ]; then
        local now_ts
        now_ts=$(date +%s)
        if [[ "$SERVER_RESET_EPOCH" =~ ^[0-9]+$ ]] && [ "$SERVER_RESET_EPOCH" -gt "$now_ts" ]; then
            write_state_file "$SERVER_RESET_EPOCH"
            echo $(( SERVER_RESET_EPOCH + RENEWAL_BUFFER ))
        else
            echo "0"   # no known window: ping now; the reply tells us the real reset time
        fi
        return 0
    fi

    local attempt=0
    while true; do
        attempt=$((attempt + 1))

        local end_epoch
        end_epoch=$(get_block_end_epoch)
        local ret=$?

        if [ $ret -eq 0 ] && [ -n "$end_epoch" ]; then
            # Active block found - target is RENEWAL_BUFFER past ccusage's block end time (fallback path)
            local target=$(( end_epoch + RENEWAL_BUFFER ))
            write_state_file "$end_epoch"
            echo "$target"
            return 0
        elif [ $ret -eq 3 ]; then
            # No active block - signal to renew immediately
            echo "0"
            return 0
        else
            # ccusage/jq unavailable - retry
            log_message "⚠️  ccusage unavailable (attempt $attempt), retrying in 5 minutes..."
            sleep 300
        fi
    done
}

# Main daemon loop
main() {
    # Check if already running
    if [ -f "$PID_FILE" ]; then
        OLD_PID=$(cat "$PID_FILE")
        if kill -0 "$OLD_PID" 2>/dev/null; then
            echo "Daemon already running with PID $OLD_PID"
            exit 1
        else
            log_message "Removing stale PID file"
            rm -f "$PID_FILE"
        fi
    fi
    
    # Save PID
    echo $$ > "$PID_FILE"

    # Save daemon configuration
    save_daemon_config

    log_message "=== Claude Auto-Renewal Daemon Started ==="
    log_message "PID: $$"
    log_message "Logs: $LOG_FILE"

    # Check for start and stop times
    if [ -f "$START_TIME_FILE" ]; then
        start_epoch=$(cat "$START_TIME_FILE")
        log_message "Start time configured: $(date -d "@$start_epoch" 2>/dev/null || date -r "$start_epoch")"
    else
        log_message "No start time set - will begin monitoring immediately"
    fi
    
    if [ -f "$STOP_TIME_FILE" ]; then
        stop_epoch=$(cat "$STOP_TIME_FILE")
        log_message "Stop time configured: $(date -d "@$stop_epoch" 2>/dev/null || date -r "$stop_epoch")"
    else
        log_message "No stop time set - will monitor continuously"
    fi
    
    # Check for custom message
    if [ -f "$MESSAGE_FILE" ]; then
        custom_message=$(cat "$MESSAGE_FILE")
        log_message "Custom renewal message configured: \"$custom_message\""
    else
        log_message "Using default random greeting messages for renewal"
    fi
    
    # Check ccusage/jq availability at startup (non-fatal; get_renewal_target_epoch retries)
    if ! get_ccusage_cmd &> /dev/null; then
        log_message "WARNING: ccusage not found. Will retry until available."
        log_message "Install ccusage: npm install -g ccusage"
    elif ! command -v jq &> /dev/null; then
        log_message "WARNING: jq not found. Will retry until available."
        log_message "Install jq: sudo apt-get install jq"
    else
        log_message "✅ ccusage and jq available"
    fi

    # Check for a stored limit reset epoch (persisted across crash/SIGKILL)
    if [ -f "$LIMIT_RESET_FILE" ]; then
        local stored_reset
        stored_reset=$(cat "$LIMIT_RESET_FILE")
        local now
        now=$(date +%s)
        if [ -n "$stored_reset" ] && [ "$stored_reset" -gt "$now" ]; then
            local reset_display
            reset_display=$(date -d "@$stored_reset" '+%Y-%m-%d %H:%M' 2>/dev/null)
            log_message "⚠️  Stored usage limit reset found — renewal blocked until $reset_display"
            LIMIT_RESET_EPOCH="$stored_reset"
        else
            rm -f "$LIMIT_RESET_FILE"
        fi
    fi

    # Main loop
    while true; do
        skip_scheduling=false  # reset each iteration

        # After a limit sleep or failed ping, ccusage may show a phantom block created by
        # the rejected message itself (2026-12-15: 16:00-21:00 block from a refused ping).
        # Renew directly instead of trusting it.
        if [ "$FORCE_RENEW" = "true" ]; then
            FORCE_RENEW=false
            log_message "Forced renewal — ignoring ccusage block state..."
            skip_scheduling=true
        fi

        # Check if we should schedule next day restart first
        if should_restart_tomorrow; then
            log_message "🛑 Stop time reached. Scheduling restart for tomorrow..."
            schedule_next_day_restart
            
            # Wait for tomorrow's start time
            while ! is_monitoring_active; do
                time_until_start=$(get_time_until_start)
                hours=$((time_until_start / 3600))
                minutes=$(((time_until_start % 3600) / 60))
                
                if [ "$hours" -gt 0 ]; then
                    log_message "⏰ Waiting for tomorrow's start time (${hours}h ${minutes}m remaining)..."
                    sleep 3600  # Check every hour when waiting for tomorrow
                else
                    log_message "⏰ Waiting for start time (${minutes}m remaining)..."
                    sleep 300   # Check every 5 minutes when close
                fi
            done
            
            log_message "🌅 New day started! Resuming monitoring..."
            continue
        fi
        
        # Check if we're in monitoring window
        if ! is_monitoring_active; then
            # Calculate time until start or reason for inactivity
            if [ -f "$START_TIME_FILE" ]; then
                time_until_start=$(get_time_until_start)
                hours=$((time_until_start / 3600))
                minutes=$(((time_until_start % 3600) / 60))
                seconds=$((time_until_start % 60))
                
                if [ "$time_until_start" -gt 0 ]; then
                    # Before start time
                    if [ "$hours" -gt 0 ]; then
                        log_message "⏰ Waiting for start time (${hours}h ${minutes}m remaining)..."
                        sleep 300  # Check every 5 minutes when waiting
                    elif [ "$minutes" -gt 2 ]; then
                        log_message "⏰ Waiting for start time (${minutes}m ${seconds}s remaining)..."
                        sleep 60   # Check every minute when close
                    elif [ "$time_until_start" -gt 10 ]; then
                        log_message "⏰ Waiting for start time (${minutes}m ${seconds}s remaining)..."
                        sleep 10   # Check every 10 seconds when very close
                    else
                        log_message "⏰ Waiting for start time (${seconds}s remaining)..."
                        sleep 2    # Check every 2 seconds when imminent
                    fi
                else
                    # Past stop time, waiting for tomorrow
                    log_message "🛑 Past stop time, waiting for tomorrow..."
                    sleep 300
                fi
            else
                # No start time but inactive - must be past stop time
                log_message "🛑 Past stop time, no restart scheduled..."
                sleep 300
            fi
            continue
        fi
        
        # If we just entered active time, log it
        if [ -f "$START_TIME_FILE" ]; then
            # Check if this is the first time we're active today
            if [ ! -f "${START_TIME_FILE}.activated" ]; then
                log_message "✅ Start time reached! Beginning auto-renewal monitoring..."
                touch "${START_TIME_FILE}.activated"
            fi
        fi

        # Renew-on-start: if marker file exists, skip scheduling and renew immediately
        if [ -f "$RENEW_ON_START_FILE" ]; then
            rm -f "$RENEW_ON_START_FILE"
            log_message "Renew-on-start triggered — skipping scheduling, renewing immediately..."
            skip_scheduling=true
        fi

        if [ "$skip_scheduling" != "true" ]; then
            # === DETERMINE NEXT RENEWAL TIME ===
            # Query ccusage for the active block's endTime. Retries every 5 min on error.
            # Target is RENEWAL_BUFFER past the server-reported window end (ccusage only as fallback).
            local target_epoch
            target_epoch=$(get_renewal_target_epoch)

            if [ "$target_epoch" -eq 0 ]; then
                # No active block found - fresh start or block already expired; renew now
                log_message "No active session block found, renewing immediately..."
            else
                local renewal_time_str
                renewal_time_str=$(date -d "@$target_epoch" '+%H:%M')

                # If renewal target is past stop time, sleep until stop and let loop handle it
                if [ -f "$STOP_TIME_FILE" ]; then
                    local stop_epoch
                    stop_epoch=$(cat "$STOP_TIME_FILE")
                    if [ "$target_epoch" -gt "$stop_epoch" ]; then
                        local stop_time_str
                        stop_time_str=$(date -d "@$stop_epoch" '+%H:%M')
                        log_message "Next renewal at $renewal_time_str is past stop time $stop_time_str — skipping"
                        local wait_seconds=$(( stop_epoch - $(date +%s) ))
                        if [ "$wait_seconds" -gt 0 ]; then
                            sleep "$wait_seconds" &
                            SLEEP_PID=$!
                            wait "$SLEEP_PID" 2>/dev/null
                            SLEEP_PID=""
                        fi
                        continue
                    fi
                fi

                # Sleep precisely until RENEWAL_BUFFER seconds past the window end
                local now
                now=$(date +%s)
                local wait_seconds=$(( target_epoch - now ))
                if [ "$wait_seconds" -gt 0 ]; then
                    log_message "Next renewal at $renewal_time_str — sleeping ${wait_seconds}s..."
                    sleep "$wait_seconds" &
                    SLEEP_PID=$!
                    wait "$SLEEP_PID" 2>/dev/null
                    SLEEP_PID=""
                else
                    log_message "Target time $renewal_time_str already passed, renewing now..."
                fi
            fi
        fi

        # === RENEWAL ===
        log_message "=== Starting renewal ==="

        # If a weekly limit reset is pending, sleep until RENEWAL_BUFFER past it
        local now
        now=$(date +%s)
        if [ "$LIMIT_RESET_EPOCH" -gt "$now" ]; then
            local wait_seconds=$(( LIMIT_RESET_EPOCH - now ))
            local reset_display
            reset_display=$(date -d "@$LIMIT_RESET_EPOCH" '+%Y-%m-%d %H:%M' 2>/dev/null)
            log_message "⚠️  Usage limit active — sleeping until $reset_display (${wait_seconds}s)..."
            sleep "$wait_seconds" &
            SLEEP_PID=$!
            wait "$SLEEP_PID" 2>/dev/null
            SLEEP_PID=""
            LIMIT_RESET_EPOCH=0
            rm -f "$LIMIT_RESET_FILE"
            FORCE_RENEW=true
            continue
        fi

        if [ "$skip_scheduling" != "true" ] && [ "$SERVER_RESET_SUPPORTED" = "false" ]; then
            # Legacy (ccusage) mode only. With server reset times the ping itself is the
            # check: it is cheap, and ccusage can show an "active" block that is not one.
            # Skip renewal if any active billing block already exists
            get_block_end_epoch > /dev/null 2>&1
            if [ $? -eq 0 ]; then
                log_message "✅ Active session already exists — skipping renewal"
                date +%s > "$LAST_ACTIVITY_FILE"
                continue
            fi
        fi

        start_claude_session
        local session_ret=$?

        if [ $session_ret -eq 0 ]; then
            log_message "Session created, beginning verification..."

            local max_retries=5
            local attempt=0
            local retry_delay=30
            local verified=false

            if [ -n "$SERVER_RESET_EPOCH" ]; then
                # Authoritative: the ping's own rate_limit_event. No polling needed.
                local srv_now srv_remaining_min srv_end_str
                srv_now=$(date +%s)
                srv_remaining_min=$(( (SERVER_RESET_EPOCH - srv_now) / 60 ))
                srv_end_str=$(date -d "@$SERVER_RESET_EPOCH" '+%H:%M')
                write_state_file "$SERVER_RESET_EPOCH"
                if verify_server_window "$SERVER_RESET_EPOCH" "$srv_now"; then
                    log_message "✅ Renewal verified! Server window ends $srv_end_str (${srv_remaining_min} min / $((srv_remaining_min/60))h $((srv_remaining_min%60))m remaining)"
                    log_message "   Timing source: claude rate_limit_event (server-reported)"
                    date +%s > "$LAST_ACTIVITY_FILE"
                    rm -f "$LIMIT_RESET_FILE"
                    log_message "=== Renewal sequence completed successfully ==="
                else
                    log_message "⚠️  Ping joined an existing window ending $srv_end_str (${srv_remaining_min} min left) — no new window yet; will renew ${RENEWAL_BUFFER}s after it ends"
                    date +%s > "$LAST_ACTIVITY_FILE"
                fi
                verified=true
                max_retries=0   # skip the ccusage polling loop below
            fi

            while [ $attempt -lt $max_retries ] && [ "$verified" = false ]; do
                attempt=$((attempt + 1))
                log_message "Verification attempt $attempt/$max_retries..."

                # Wait a moment for session to register with API
                sleep 5

                verify_session_active
                local verify_ret=$?
                local minutes=$(( REMAINING_SECONDS / 60 ))

                if [ $verify_ret -eq 0 ]; then
                    log_message "✅ Renewal verified! Active session with $minutes min ($((minutes/60))h $((minutes%60))m) remaining"
                    log_message "   Timing source: $TIMING_SOURCE (API-verified)"
                    date +%s > "$LAST_ACTIVITY_FILE"
                    rm -f "$LIMIT_RESET_FILE"
                    verified=true
                else
                    log_verification_status "$verify_ret"
                    if [ $attempt -lt $max_retries ]; then
                        case $attempt in
                            1) retry_delay=30 ;;
                            2) retry_delay=60 ;;
                            3) retry_delay=120 ;;
                            *) retry_delay=300 ;;
                        esac
                        log_message "   Retrying in $((retry_delay/60))m ${retry_delay}s..."
                        sleep $retry_delay
                    fi
                fi
            done

            if [ "$verified" = true ]; then
                [ -n "$SERVER_RESET_EPOCH" ] || log_message "=== Renewal sequence completed successfully ==="
            else
                log_message "=== Renewal sequence failed after $max_retries verification attempts ==="
                log_message "⚠️  Session may still be active - check manually with 'ccusage blocks'"
            fi
        elif [ $session_ret -eq 2 ]; then
            # Usage limit hit — LIMIT_RESET_EPOCH and LIMIT_RESET_FILE already set in start_claude_session
            local wait_seconds=$(( LIMIT_RESET_EPOCH - $(date +%s) ))
            local reset_display
            reset_display=$(date -d "@$LIMIT_RESET_EPOCH" '+%Y-%m-%d %H:%M' 2>/dev/null)
            log_message "   Sleeping until $reset_display (${wait_seconds}s)..."
            sleep "$wait_seconds" &
            SLEEP_PID=$!
            wait "$SLEEP_PID" 2>/dev/null
            SLEEP_PID=""
            LIMIT_RESET_EPOCH=0
            rm -f "$LIMIT_RESET_FILE"
            FORCE_RENEW=true
        else
            log_message "❌ Failed to create Claude session — retrying in 5 minutes"
            FORCE_RENEW=true
            sleep 300
        fi

        # Loop back to top: query ccusage for the next block's endTime
    done
}

# Start the daemon (only when executed directly, so tests can source the functions)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi
