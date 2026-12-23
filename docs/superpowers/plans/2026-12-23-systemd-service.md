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

At the top of `stop_daemon`:

```diff
 stop_daemon() {
+    if use_systemd && systemctl --user is-active --quiet "$SERVICE_NAME"; then
+        print_status "Stopping $SERVICE_NAME service..."
+        systemctl --user stop "$SERVICE_NAME" && print_status "Daemon stopped successfully"
+        return
+    fi
     if [ ! -f "$PID_FILE" ]; then
```

Test first: `test-service.sh` with a temporary `HOME` and a stub `systemctl` that records
its arguments.

## 2. `claude-auto-renew-daemon.sh`: stale PID check in `main()`

Why: after a hard power-off the PID file survives, and a reused PID would block autostart.

```diff
-        if kill -0 "$OLD_PID" 2>/dev/null; then
+        if kill -0 "$OLD_PID" 2>/dev/null &&
+           grep -qa 'claude-auto-renew-daemon' "/proc/$OLD_PID/cmdline" 2>/dev/null; then
```

## 3. Cutover

1. Stop the running daemon (`kill`, started 2026-12-22 11:21).
2. `systemctl --user start claude-auto-renew`.
3. Check: MainPID matches the PID file, the log shows "Renewal verified", SIGKILL brings
   it back, `manager stop` stays stopped for over 60s, `manager start` recovers.

## Not covered

An actual reboot. A kill of the whole user manager (as on 03-23) restarts the daemon only
once the user manager is running again.
