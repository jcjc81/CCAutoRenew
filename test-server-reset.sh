#!/bin/bash
# Tests for scheduling renewals from the server's reset time (rate_limit_event.resetsAt).
# Fixtures are verbatim lines captured from `claude -p --output-format stream-json --verbose`
# on 2026-12-16.

PASS=0; FAIL=0
ok()  { echo "[PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (expected '$3', got '$2')"; }

TMPHOME=$(mktemp -d); trap 'rm -rf "$TMPHOME"' EXIT; export HOME="$TMPHOME"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/claude-auto-renew-daemon.sh"

EVENT='{"type":"rate_limit_event","subtype":null,"rate_limit_info":{"status":"allowed","resetsAt":1797447600,"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"member_zero_credit_limit","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.03,"resetsAt":1797447600,"status":"allowed"},"seven_day":{"utilization":0.49,"resetsAt":1797894000,"status":"allowed"}},"usageScopes":{"others":{}}}}'
RESULT='{"type":"result","subtype":"success","is_error":false,"result":"Hey! 👋 What would you like to work on today?"}'
STREAM=$'{"type":"system","subtype":"init"}\n'"$EVENT"$'\n'"$RESULT"
ARRAY="[{\"type\":\"system\",\"subtype\":\"init\"},$EVENT,$RESULT]"
NOW=1797429817   # captured at 22:03:37 SGT, window ends 03:00 (1797447600)

# --- parse_server_reset_epoch: stream-json and json-array formats ---
eq "parses five_hour resetsAt from stream-json" "$(parse_server_reset_epoch "$STREAM")" 1797447600
eq "parses five_hour resetsAt from json array"  "$(parse_server_reset_epoch "$ARRAY")"  1797447600
eq "ignores seven_day (picks five_hour)"        "$(parse_server_reset_epoch "$EVENT")"  1797447600
if parse_server_reset_epoch "no json here" >/dev/null; then bad "returns failure when no event"; else ok "returns failure when no event"; fi
if parse_server_reset_epoch "$RESULT" >/dev/null; then bad "returns failure when result only"; else ok "returns failure when result only"; fi

# --- extract_result_text ---
eq "extracts reply text from stream-json" "$(extract_result_text "$STREAM")" "Hey! 👋 What would you like to work on today?"
eq "extracts reply text from json array"  "$(extract_result_text "$ARRAY")"  "Hey! 👋 What would you like to work on today?"
eq "falls back to raw text when not JSON" "$(extract_result_text "plain text")" "plain text"

# JSON without a result event (e.g. killed by timeout) must NOT be dumped raw into the log
NORES=$'{"type":"system","subtype":"init","cwd":"/home/secret/project","session_id":"abc"}'
out=$(extract_result_text "$NORES")
case "$out" in *secret*|*session_id*) bad "JSON without result is not logged raw";; *) ok "JSON without result is not logged raw";; esac
[ -n "$out" ] && ok "JSON without result yields a summary line" || bad "JSON without result yields a summary line"

# --- plausibility: reject past / absurd epochs ---
server_reset_is_plausible 1797447600 "$NOW" && ok "accepts reset 4h56m ahead" || bad "accepts reset 4h56m ahead"
server_reset_is_plausible 1797429000 "$NOW" && bad "rejects reset in the past" || ok "rejects reset in the past"
server_reset_is_plausible $((NOW + 6*3600)) "$NOW" && bad "rejects reset >5h15m ahead" || ok "rejects reset >5h15m ahead"
server_reset_is_plausible abc "$NOW" && bad "rejects non-numeric" || ok "rejects non-numeric"

# --- verify_server_window: renewal counts only if >60 min remain ---
verify_server_window 1797447600 "$NOW" && ok "verified: 4h56m remaining" || bad "verified: 4h56m remaining"
verify_server_window $((NOW + 25*60)) "$NOW" && bad "NOT verified: ping joined old window (25 min left)" || ok "NOT verified: ping joined old window (25 min left)"

# --- scheduling: target = server reset + 1 min, no ccusage involved ---
eq "renewal buffer is 60s" "$RENEWAL_BUFFER" 60
SERVER_RESET_SUPPORTED=unknown
SERVER_RESET_EPOCH=$(( $(date +%s) + 7200 ))
eq "target is server reset + 1 min" "$(get_renewal_target_epoch)" "$(( SERVER_RESET_EPOCH + 60 ))"
SERVER_RESET_EPOCH=$(( $(date +%s) - 10 ))
eq "past/unknown reset -> renew now (0)" "$(get_renewal_target_epoch)" 0
SERVER_RESET_EPOCH=""
eq "no known reset -> renew now (0)" "$(get_renewal_target_epoch)" 0

# --- start_claude_session with a fake `claude` on PATH ---
FAKEBIN=$(mktemp -d)
cat > "$FAKEBIN/claude" <<'FAKE'
#!/bin/bash
cat > /dev/null
if [ "$FAKE_MODE" = "event" ]; then
    echo "$FAKE_EVENT"
fi
echo '{"type":"result","subtype":"success","is_error":false,"result":"ok"}'
FAKE
chmod +x "$FAKEBIN/claude"
export PATH="$FAKEBIN:$PATH"
export FAKE_EVENT="$(echo "$EVENT" | sed "s/1797447600/$(( $(date +%s) + 9000 ))/g")"
MIN_PING_INTERVAL=0; export FAKE_MODE=event

# A later successful ping WITHOUT a reset time must switch to ccusage mode (no tight ping loop)
FAKE_MODE=event; SERVER_RESET_SUPPORTED=unknown; start_claude_session >/dev/null
eq "ping with event -> supported=true" "$SERVER_RESET_SUPPORTED" true
FAKE_MODE=none; start_claude_session >/dev/null
eq "later ping without event -> supported=false" "$SERVER_RESET_SUPPORTED" false
eq "later ping without event -> epoch cleared" "$SERVER_RESET_EPOCH" ""
FAKE_MODE=event; start_claude_session >/dev/null
eq "good ping restores supported=true" "$SERVER_RESET_SUPPORTED" true

# Minimum interval between pings is enforced
MIN_PING_INTERVAL=2; LAST_PING_EPOCH=$(date +%s)
t0=$(date +%s); FAKE_MODE=event start_claude_session >/dev/null; t1=$(date +%s)
[ $(( t1 - t0 )) -ge 2 ] && ok "enforces minimum ping interval" || bad "enforces minimum ping interval (waited $((t1-t0))s)"
rm -rf "$FAKEBIN"

echo; echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
