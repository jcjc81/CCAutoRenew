# systemd user service: remaining steps

Done: parser fix (`a0bb941`), `claude-auto-renew.service` installed and enabled (not started).

Pending approval: the two edits below and the cutover.

## 1. `claude-daemon-manager.sh`: go through systemd when the unit is installed

Why: a plain `kill` is deferred while the daemon is in a foreground `sleep`, so `stop`
falls through to `kill -9`, which `Restart=on-failure` treats as a crash. And `start`
with `nohup` would run a daemon that systemd does not supervise.

After `source "$SCRIPT_DIR/lib/ccusage-utils.sh"`:

```diff
+SERVICE_NAME="claude-auto-renew"
+# Looked up under $HOME so tests with a temporary HOME never control the real service
+SERVICE_FILE="$HOME/.config/systemd/user/$SERVICE_NAME.service"
+use_systemd() { [ -f "$SERVICE_FILE" ] && command -v systemctl > /dev/null 2>&1; }
```

In `start_daemon`:

```diff
     touch "$HOME/.claude-auto-renew-renew-on-start"
-    nohup "$DAEMON_SCRIPT" > /dev/null 2>&1 &
+    if use_systemd; then
+        systemctl --user start "$SERVICE_NAME"
+    else
+        nohup "$DAEMON_SCRIPT" > /dev/null 2>&1 &
+    fi
```

At the top of `stop_daemon`. `systemctl stop` runs whenever the unit is installed, because
`is-active` is false while the unit waits out `RestartSec`, and it would then come back:

```diff
 stop_daemon() {
+    if use_systemd; then
+        print_status "Stopping $SERVICE_NAME service..."
+        systemctl --user stop "$SERVICE_NAME"
+        # A daemon started by hand is outside the service: fall through to stop it
+        if ! daemon_pid_alive; then
+            print_status "Daemon stopped successfully"
+            return 0
+        fi
+    fi
     if [ ! -f "$PID_FILE" ]; then
```

Test first: `test-service.sh` with a temporary `HOME` and a stub `systemctl` that records
its arguments.

## 2. Stale PID check (daemon and manager)

Why: after a hard power-off the PID file survives. A reused PID would block autostart,
`manager start` would refuse to start, and `manager stop` would kill an unrelated process.

Add to `lib/ccusage-utils.sh`:

```diff
+# True only if the PID file names a live process that is this daemon
+daemon_pid_alive() {
+    local pid
+    pid=$(cat "$HOME/.claude-auto-renew-daemon.pid" 2>/dev/null) || return 1
+    kill -0 "$pid" 2>/dev/null && grep -qa 'claude-auto-renew-daemon' "/proc/$pid/cmdline" 2>/dev/null
+}
```

`claude-auto-renew-daemon.sh`, `main()`:

```diff
-        if kill -0 "$OLD_PID" 2>/dev/null; then
+        if daemon_pid_alive; then
```

`claude-daemon-manager.sh`, the four PID checks:

```diff
 # start_daemon
-        if kill -0 "$PID" 2>/dev/null; then
+        if daemon_pid_alive; then
 # stop_daemon, dash_daemon
-    if ! kill -0 "$PID" 2>/dev/null; then
+    if ! daemon_pid_alive; then
 # status_daemon
-    if kill -0 "$PID" 2>/dev/null; then
+    if daemon_pid_alive; then
```

`/proc` is Linux-only; the README also mentions macOS, so fall back to `ps -p "$pid" -o args=`
there if macOS matters.

## 3. `stop-daemon.sh` and CLAUDE.md

`stop-daemon.sh` runs `pkill`, then `pkill -9` after 1s. A plain kill is deferred during a
foreground `sleep`, so the `-9` counts as a crash and the service returns. Before the `pkill`:

```diff
+# Stop through the manager first, which stops the systemd service if installed
+"$(cd "$(dirname "$0")" && pwd)/claude-daemon-manager.sh" stop || true
+
 # Kill all instances of the daemon script
```

CLAUDE.md: rewrite the `nohup` sentence and the "does not control the service yet" paragraph.

## 4. Cutover

1. Stop the running daemon (`kill`, started 2026-12-22 11:21).
2. `systemctl --user start claude-auto-renew`.
3. Check: MainPID matches the PID file, the log shows "Renewal verified" or "Ping joined an existing window" (expected
   when under 60 minutes remain), SIGKILL brings
   it back, `manager stop` stays stopped for over 60s, `manager start` recovers.

## Not covered

An actual reboot. A kill of the whole user manager (as on 03-23) restarts the daemon only
once the user manager is running again.
