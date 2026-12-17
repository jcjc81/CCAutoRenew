#!/bin/bash
# Tests for the window sample log (~/.claude-auto-renew-windows.jsonl) and window-report.sh.

PASS=0; FAIL=0
ok()  { echo "[PASS] $1"; PASS=$((PASS+1)); }
bad() { echo "[FAIL] $1"; FAIL=$((FAIL+1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 (expected '$3', got '$2')"; }

TMPHOME=$(mktemp -d); trap 'rm -rf "$TMPHOME"' EXIT; export HOME="$TMPHOME"
export TZ=UTC
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/claude-auto-renew-daemon.sh"

# Verbatim captured rate_limit_event (2026-12-16): five_hour utilization is a FRACTION (0.03 = 3%)
EVENT='{"type":"rate_limit_event","subtype":null,"rate_limit_info":{"status":"allowed","resetsAt":1797447600,"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"member_zero_credit_limit","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":0.03,"resetsAt":1797447600,"status":"allowed"},"seven_day":{"utilization":0.49,"resetsAt":1797894000,"status":"allowed"}},"usageScopes":{"others":{}}}}'

# --- parse_server_utilization ---
eq "parses five_hour utilization (not seven_day)" "$(parse_server_utilization "$EVENT")" 0.03
if parse_server_utilization "no json" >/dev/null; then bad "utilization: failure when absent"; else ok "utilization: failure when absent"; fi

# --- log_window_sample ---
last() { tail -n1 "$WINDOW_LOG_FILE"; }
field() { last | jq -r ".$1"; }
R1=1797447600; R2=$((R1 + 18000))

log_window_sample 1797429800 $R1 0.03
eq "first sample: one line"            "$(wc -l < "$WINDOW_LOG_FILE" | tr -d ' ')" 1
eq "first sample: valid JSON reset_at" "$(field reset_at)" $R1
eq "first sample: ping_at"             "$(field ping_at)" 1797429800
eq "first sample: utilization"         "$(field utilization)" 0.03
eq "first sample: prev_reset_at null"  "$(field prev_reset_at)" null
eq "first sample: opener unknown"      "$(field opener)" unknown
eq "log file mode is 600"              "$(stat -c %a "$WINDOW_LOG_FILE")" 600

log_window_sample 1797440000 $R1 0.10
eq "same reset_at -> opener same"      "$(field opener)" same
eq "same: prev_reset_at recorded"      "$(field prev_reset_at)" $R1

log_window_sample $((R1 + 60)) $R2 0.005
eq "new window, low utilization -> opener ping"  "$(field opener)" ping
eq "new window: prev_reset_at recorded"          "$(field prev_reset_at)" $R1

R3=$((R2 + 18000))
log_window_sample $((R2 + 60)) $R3 0.30
eq "new window, already used -> opener other"    "$(field opener)" other

R4=$((R3 + 18000))
log_window_sample $((R3 - 3600)) $R4 0.001
eq "new reset before previous ended -> unknown"  "$(field opener)" unknown

log_window_sample $((R4 + 60)) $((R4 + 18000)) ""
eq "missing utilization -> null, opener unknown" "$(field utilization)|$(field opener)" "null|unknown"

n=$(wc -l < "$WINDOW_LOG_FILE" | tr -d ' ')
log_window_sample abc 123 0.1; log_window_sample 123 abc 0.1
eq "non-numeric input is rejected (no line written)" "$(wc -l < "$WINDOW_LOG_FILE" | tr -d ' ')" "$n"
if grep -qiE 'secret|cwd|session' "$WINDOW_LOG_FILE"; then bad "log holds only epochs/numbers"; else ok "log holds only epochs/numbers"; fi

# --- window-report.sh ---
REPORT="$SCRIPT_DIR/window-report.sh"
SAMPLE=$(mktemp)
mk() { jq -nc --argjson p "$1" --argjson r "$2" --arg o "$3" '{ping_at:$p,reset_at:$r,utilization:0.01,prev_reset_at:null,opener:$o}'; }
# start = reset - 18000.  A: start on the hour, ping 300s after   -> hour
# B: start 20:30 past hour, ping 3s after                         -> tracks ping
# D: start on the hour, ping 60s after (the daemon's real pattern)    -> hour (NOT tracks ping)
# C: start 20:00 past hour, ping 600s after                       -> 10-minute mark
S_A=1797447600;           mk $((S_A + 300))  $((S_A + 18000)) ping  >> "$SAMPLE"
S_B=$((1797447600 + 1230)); mk $((S_B + 3))    $((S_B + 18000)) ping  >> "$SAMPLE"
S_C=$((1797447600 + 1200)); mk $((S_C + 600))  $((S_C + 18000)) ping  >> "$SAMPLE"
S_D=1797465600;           mk $((S_D + 60))   $((S_D + 18000)) ping  >> "$SAMPLE"
mk 1797500000 1797518000 other >> "$SAMPLE"
out=$("$REPORT" "$SAMPLE" 2>&1)
case "$out" in *"ping-opened windows: 4"*) ok "report counts ping-opened windows";; *) bad "report counts ping-opened windows";; esac
case "$out" in *"tracks ping time (±10s): 1"*) ok "report: tracks ping time = 1";; *) bad "report: tracks ping time = 1";; esac
case "$out" in *"start on the hour: 2"*) ok "report: start on the hour = 2 (60s offset is not tracking)";; *) bad "report: start on the hour = 2 (60s offset is not tracking)";; esac
case "$out" in *"start on a 10-minute mark: 1"*) ok "report: 10-minute mark = 1";; *) bad "report: 10-minute mark = 1";; esac
case "$out" in *"other opener (not counted): 1"*) ok "report: non-ping rows listed, not counted";; *) bad "report: non-ping rows listed, not counted";; esac
"$REPORT" /nonexistent >/dev/null 2>&1 && bad "report fails on missing file" || ok "report fails on missing file"
rm -f "$SAMPLE"

echo; echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
