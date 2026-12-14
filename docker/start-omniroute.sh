#!/bin/bash
source /custom-cont-init.d/common.sh || exit 1

SRC="/custom-cont-init.d/OmniRoute.desktop"

# Sync desktop file for autostart and desktop icon
# sync_desktop_file "$SRC" "/config/.config/autostart/OmniRoute.desktop"
# sync_desktop_file "$SRC" "/config/Desktop/OmniRoute.desktop"

# Prep nodejs npm for OmniRoute 
chown abc:abc -R /usr/local/bin/omniroute

runuser -l abc <<'EOF'
source /custom-cont-init.d/common.sh || exit 1

# Prep nodejs npm for OmniRoute 
sudo rm -rf /config/.npm

# Ensure OmniRoute is owned by abc
ensure_ownership "/usr/local/lib/node_modules/omniroute/app/logs"
ensure_ownership "/usr/local/lib/node_modules/omniroute" &

# Check if OmniRoute should be initialized
[ -f "/config/.omniroute/storage.sqlite" ] && export INIT_OMNIROUTE="0" || export INIT_OMNIROUTE="1"

# Start OmniRoute
echo "[start-omniroute] Starting OmniRoute..."
export REDIS_URL=""
export OMNIROUTE_FETCH_START_TIMEOUT_CAP_MS=300000
export STREAM_READINESS_TIMEOUT_MS=300000
export STREAM_READINESS_MAX_TIMEOUT_MS=600000

# Keep-alive supervisor for OmniRoute (replaces the fire-and-forget nohup serve).
# The loop runs in the background so the fresh-init block below (healthz wait,
# requireLogin flip, combo create) keeps executing while it holds the port.
# A bare `nohup omniroute serve &` never restarted a dead serve process, leaving
# the webtop routerless until the container was rebuilt.
#
# flock on a dedicated lockfile makes this loop start exactly once per container:
# a re-run of this init script (or a second boot) is a no-op while the loop is
# alive, so two loops never fight for port 20128.
# /tmp is world-writable, so the lock and log are writable by the abc user that
# this whole block runs under.
export OMNIROUTE_LOG="/tmp/omniroute.log"
export OMNIROUTE_LOCK="/tmp/omniroute.lock"
export OMNIROUTE_SUPERVISOR_LOG="/tmp/omniroute-supervisor.log"
OMNIROUTE_RESTART_DELAY="${OMNIROUTE_RESTART_DELAY:-3}"

(
    # Survive a terminal/session hangup, as the previous nohup did for the serve process.
    trap '' HUP

    # Single-instance guard: exit quietly if another loop already owns the lock.
    flock -n 9 || exit 0

    # Supervisor's own pid. `$$` reports the parent shell -- this block runs under
    # `runuser -l abc` (zsh), where $BASHPID is unset and $$ is still the parent,
    # and that parent exits once init finishes. `sh -c 'echo $PPID'` reports this
    # subshell, whose pid stays valid for the loop's whole lifetime.
    OMNIROUTE_SUPERVISOR_PID="$(sh -c 'echo $PPID')"

    # Hold the lock for the whole lifetime of the loop (fd 9 is closed on exit).
    while true; do
        echo "[start-omniroute] $(date '+%Y-%m-%dT%H:%M:%S') omniroute serve starting (supervisor pid $OMNIROUTE_SUPERVISOR_PID)" >> "$OMNIROUTE_LOG"
        # Runs in the loop's foreground (no inner nohup/background) so its exit is observed directly.
        omniroute serve --no-open --log >> "$OMNIROUTE_LOG" 2>&1
        rc=$?
        echo "[start-omniroute] $(date '+%Y-%m-%dT%H:%M:%S') omniroute serve exited (rc=$rc), restarting in ${OMNIROUTE_RESTART_DELAY}s" >> "$OMNIROUTE_LOG"
        # Bounded backoff so a crash-looping binary cannot spin hot.
        sleep "$OMNIROUTE_RESTART_DELAY"
    done
) 9> "$OMNIROUTE_LOCK" >> "$OMNIROUTE_SUPERVISOR_LOG" 2>&1 &

if [ "$INIT_OMNIROUTE" -eq "1" ]; then
    echo "[start-omniroute] OmniRoute is fresh. Creating auto-fastest combo..."

    # Wait for OmniRoute to be ready
    MAX_ATTEMPTS=180
    for ((attempt=1; attempt<=MAX_ATTEMPTS; attempt++)); do
        echo "[start-omniroute] Waiting for OmniRoute to be ready (attempt $attempt/$MAX_ATTEMPTS)..."
        
        if curl -s --max-time 3 -o /dev/null -w "%{http_code}" http://localhost:20128/healthz | grep -q "200"; then
            break
        fi
        if [ "$attempt" -eq "$MAX_ATTEMPTS" ]; then
            echo "[start-omniroute] Error: OmniRoute failed to start after $MAX_ATTEMPTS attempts."
            exit 1
        fi
        sleep 1
    done


    # Switch OmniRoute to not require login for now, can enable later
    echo "[start-omniroute] Switching OmniRoute to not require login..."
    python3 -c "
    import sqlite3
    conn = sqlite3.connect('/config/.omniroute/storage.sqlite')
    conn.execute('UPDATE key_value SET value = ? WHERE key = ?', ('false', 'requireLogin'))
    conn.commit()
    conn.close()
    "

    # Create auto-fastest combo (.50 change cli that needs --models)
    while ! omniroute combo create auto-fastest --strategy auto --models '["oc/deepseek-v4-flash-free","oc/big-pickle","opencode-zen/deepseek-v4-flash-free","opencode-zen/hy3-free","opencode-zen/mimo-v2.5-free","opencode-zen/north-mini-code-free","opencode-zen/nemotron-3-ultra-free","opencode-zen/big-pickle"]' ; do
        echo "[start-omniroute] omniroute still not ready yet, retrying..."
        sleep 3
    done
    echo "[start-omniroute] OmniRoute Combo auto-fastest created!"

    # Enable OmniRoute MCP if not already enabled
    # if omniroute mcp status --json 2>/dev/null | python3 -c "import sys,json;exit(0 if json.load(sys.stdin).get('enabled') else 1)"; then
    #     echo "[start-omniroute] MCP enabled"
    # else
    #     echo "[start-omniroute] Enabling MCP..."
    #     curl -s -X PATCH http://localhost:20128/api/settings \
    #         -H "Content-Type: application/json" -d '{"mcpEnabled":true}' >/dev/null
    #     echo "[start-omniroute] MCP enabled"
    # fi

    # Add omniroute MCP to hermes
    # yes Y | hermes mcp add omniroute --command omniroute --args --mcp

    echo "[start-omniroute] OmniRoute initialization complete!"
else
    echo "[start-omniroute] OmniRoute is already initialized. Skipping..."
fi

EOF
