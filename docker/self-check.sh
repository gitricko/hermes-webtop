#!/bin/bash
# self-check.sh — Hermes-WebTop boot-time health diagnostics
#
# Probes all components of the hermes-webtop stack and produces a
# human-readable health report + machine-parseable JSON summary.
#
# Auto-discovers Telegram delivery from Hermes config.yaml — no
# separate env vars needed. Falls back to stdout-only if Telegram
# is not configured (the Codespaces / first-time-user default).
#
# Behavioural env vars (thresholds only):
#   HERMES_WEBTOP_SKIP_CHECKS     — comma-separated check names to skip
#     (`services` also skips the SSH auth-state invariant, see the Services
#     section: the invariant is enforced there, next to the :22 probe).
#   HERMES_WEBTOP_DISK_WARN_PCT   — disk % threshold for warning (default: 85)
#   HERMES_WEBTOP_CRITICAL_SERVICES — space-separated ports whose failure →
#     exit 2 (default: 3000 8888 7352 20128 22 — includes sshd on :22).
#     The Hermes gateway (:9119) is always probed and always critical.
#     Drop 22 from the list to opt out of the sshd check in environments where
#     sshd provisioning was intentionally skipped.
#
# Exit codes:
#   0  — all checks passed (or only warnings)
#   1  — one or more warnings (disk, cron, etc.)
#   2  — one or more critical failures (service down, config broken)
#
# SSH is covered by two complementary checks: the :22 port probe in Services
# (is sshd listening?) and the auth-state invariant in the same section (is
# what it enforces still the password state start-sshd.sh intended?). The
# invariant is a regression guard, documented in place where it is enforced.

set -euo pipefail

# ── Config ──────────────────────────────────────────────────────────────────
SKIP_CHECKS="${HERMES_WEBTOP_SKIP_CHECKS:-}"
DISK_WARN_PCT="${HERMES_WEBTOP_DISK_WARN_PCT:-85}"
CRITICAL_SERVICES="${HERMES_WEBTOP_CRITICAL_SERVICES:-3000 8888 7352 20128 22}"

# Port → display-name table for the Services probe. Add a port here and to
# CRITICAL_SERVICES above and it is probed on the shared budget automatically.
SERVICE_NAMES=([3000]="WebTop" [8888]="CodeServer" [7352]="9Router"
              [20128]="OmniRoute" [22]="SSH" [9119]="HermesGateway")

HERMES_CONFIG="${HERMES_CONFIG:-$HOME/.hermes/config.yaml}"
HERMES_GATEWAY_URL="${HERMES_GATEWAY_URL:-http://localhost:9119}"
REPORT_FILE="/tmp/health-report.json"

# Colours (disabled if stderr is not a terminal, e.g. CI)
if [ -t 2 ]; then
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  BOLD='\033[1m'
  NC='\033[0m'
else
  GREEN=''; YELLOW=''; RED=''; BOLD=''; NC=''
fi

# ── State ────────────────────────────────────────────────────────────────────
CRITICAL=0
WARNINGS=0
JSON_RESULTS='[]'  # JSON array (accumulating)
TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

# ── Helpers ──────────────────────────────────────────────────────────────────
_ok()   { local label="$1" msg="$2"; printf "  ${GREEN}✅${NC} %-18s %s\n" "$label" "$msg"; }
_warn() { local label="$1" msg="$2"; printf "  ${YELLOW}⚠️ ${NC}%-18s %s\n" "$label" "$msg"; ((WARNINGS++)) || true; }
_fail() { local label="$1" msg="$2"; printf "  ${RED}❌${NC} %-18s %s\n" "$label" "$msg"; ((CRITICAL++)) || true; }

json_add() {
  # json_add <name> <status: ok|warn|fail> <message> [detail_json]
  #
  # name/status/message are passed as argv, NOT interpolated into the Python
  # source. The previous "$(echo "$m" | sed ...)" escaping emitted a literal
  # backslash-quote into the program text, which is invalid inside a
  # single-quoted Python literal: the first message containing an apostrophe
  # (e.g. "shadow hash field is '*'") raised SyntaxError and killed the whole
  # report under `set -e`. argv cannot be mis-parsed by any quoting, so any
  # message is safe now.
  local name="$1" status="$2" message="$3" detail="${4:-null}"
  JSON_RESULTS=$(echo "$JSON_RESULTS" | python3 -c "
import json,sys
results = json.loads(sys.stdin.read())
try:
    detail = json.loads(sys.argv[4])
except Exception:
    detail = None
results.append({
  'name': sys.argv[1],
  'status': sys.argv[2],
  'message': sys.argv[3],
  'detail': detail
})
print(json.dumps(results))
" "$name" "$status" "$message" "$detail") \
    || return 0   # a malformed detail must not abort the report
}

should_skip() {
  local name="$1"
  [ -z "$SKIP_CHECKS" ] && return 1  # don't skip
  for s in $(echo "$SKIP_CHECKS" | tr ',' ' '); do
    [ "$s" = "$name" ] && return 0
  done
  return 1
}

section() {
  echo ""
  echo " ${BOLD}$1${NC}"
  echo " ───────────────────────────────────────────────"
}

# yaml_get <config_file> <dotted.key.path>
# Reads a value out of a YAML file with a real parser, so that deeply indented
# keys, long comment runs and quoted scalars are handled correctly. Prints the
# value, or nothing if absent. Never fails the caller.
# e.g. yaml_get "$HERMES_CONFIG" model.default
yaml_get() {
  python3 -c '
import sys, yaml
try:
    with open(sys.argv[1]) as fh:
        node = yaml.safe_load(fh)
except Exception:
    sys.exit(0)
for key in sys.argv[2].split("."):
    if not isinstance(node, dict):
        sys.exit(0)
    node = node.get(key)
    if node is None:
        sys.exit(0)
print(node)
' "$1" "$2" 2>/dev/null || true
}

# ── Checks ───────────────────────────────────────────────────────────────────

echo ""
echo " ════════════════════════════════════════════════════════════"
echo "  ${BOLD}HERMES-WEBTOP HEALTH REPORT${NC}"
echo "  $(date -u)"
echo " ════════════════════════════════════════════════════════════"

# ── 1. Services ──────────────────────────────────────────────────────────────
section "Services"

if ! should_skip "services"; then
  # Poll all service ports until all respond or timeout
  PORT_POLL_TIMEOUT=600
  POLL_STARTED_AT=$(date +%s)

  # Probe list = the critical list (overridable) + the always-on Hermes gateway.
  PROBE_LIST="$CRITICAL_SERVICES 9119"; PROBE_LIST=$(echo "$PROBE_LIST" | tr -s ' ' ' ' | sed 's/^ //;s/ $//')
  RESPONSE_PORTS=$(echo "$PROBE_LIST" | tr ' ' '\n' | sort -u | tr '\n' ' ')

  declare -A RESPONDED=()
  for _p in $RESPONSE_PORTS; do RESPONDED["$_p"]=""; done

  while true; do
    NOW=$(date +%s)
    ELAPSED=$((NOW - POLL_STARTED_AT))

    # Collecting responses
    if [ "$ELAPSED" -gt "$PORT_POLL_TIMEOUT" ]; then
      for PORT in $RESPONSE_PORTS; do
        NAME="${SERVICE_NAMES[$PORT]:-$PORT}"
        if [ "${RESPONDED[$PORT]}" != "true" ]; then
          echo "  $NAME (:$PORT) — ❌ never responded"
        fi
      done
      break
    fi

    # Testing ports
    for PORT in $RESPONSE_PORTS; do
      NAME="${SERVICE_NAMES[$PORT]:-$PORT}"

      if [ "${RESPONDED[$PORT]}" = "true" ]; then
        continue
      fi

      # sshd (:22) is not HTTP — probe it with a TCP connect + banner read
      # instead of an HTTP status code.
      if [ "$PORT" = "22" ]; then
        SSH_BANNER=$(timeout 5 bash -c "exec 3<>/dev/tcp/localhost/$PORT; IFS= read -r -t 3 line <&3; printf '%s' \"\$line\"" 2>/dev/null || true)
        case "$SSH_BANNER" in
          SSH-*)
            echo "  $NAME (:$PORT) — ✅ accepting connections (${ELAPSED}s)"
            RESPONDED[$PORT]="true"
            ;;
          *)
            # no reply within the budget, or a non-SSH answer — keep polling
            echo "  $NAME (:$PORT) — ⚠️ no SSH banner (${ELAPSED}s) — waiting..."
            ;;
        esac
        continue
      fi

      HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://localhost:${PORT}" 2>/dev/null || HTTP_CODE="000")
      HTTP_CODE=$(echo "$HTTP_CODE" | tr -d '[:space:]')

      if [ -n "$HTTP_CODE" ] && [ "$HTTP_CODE" != "000" ]; then
        case "$HTTP_CODE" in
          2*|3*)
            echo "  $NAME (:$PORT) — ✅ HTTP ${HTTP_CODE} (${ELAPSED}s)"
            RESPONDED[$PORT]="true"
            ;;
          *)
            # 4xx/5xx = service responded but unhealthy — warn, keep polling
            echo "  $NAME (:$PORT) — ⚠️ HTTP ${HTTP_CODE} (${ELAPSED}s) — unhealthy, waiting..."
            ;;
        esac
      fi
    done

    # Check if all ports responded
    ALL_RESPONDED=true
    for port in $RESPONSE_PORTS; do
      if [ "${RESPONDED[$port]}" != "true" ]; then
        ALL_RESPONDED=false
        break
      fi
    done

    if [ "$ALL_RESPONDED" = "true" ]; then
      break
    fi

    sleep 5
  done

  if [ "$ALL_RESPONDED" = "true" ]; then
    echo ""
    _ok "Services Ports" "responding within ${ELAPSED}s"
  else
    echo ""
    _fail "Services Ports" "failed to respond within ${PORT_POLL_TIMEOUT}s"
  fi

  # ── SSH auth-state invariant (regression guard) ──────────────────────────
  # start-sshd.sh derives ONE password state from the hash file and makes the
  # two artifacts sshd actually consults agree with it. Both artifacts stay
  # silent in every other probe in this file - the port still answers "SSH-"
  # and the service still comes up - so a regression in either would otherwise
  # reach production unnoticed:
  #
  #   * an AuthenticationMethods line back in the PASSWORD config. sshd reads
  #     a comma list as SEQUENTIAL, i.e. "publickey AND password": BOTH
  #     factors would become required and a key-less device could no longer
  #     log in with the password alone. That is the incident this guards
  #     against, which is why the password state ships with NO
  #     AuthenticationMethods line at all - either factor alone suffices.
  #   * /etc/shadow disagreeing with the hash file. /etc/shadow is
  #     writable-layer state, so a password applied on an earlier boot
  #     survives an image flash; a hash removal must therefore force the
  #     field to `*`. Nothing compared the two, which is the exact gap that
  #     let the mangled-hash incident through.
  #
  # Derived from the same sources start-sshd.sh uses: the hash file on the
  # persistent volume, the config sshd reads at startup, the shadow record it
  # reads at auth time. root-only paths are read through `sudo -n` (the user
  # self-check runs as, `abc`, is in the `sudo` group on this image); when
  # neither works the check degrades to a WARNING, never to a silent pass.
  SSHD_AUTH_CFG="/etc/ssh/sshd_config"
  SSHD_AUTH_HASH_FILE="/config/.ssh-host/abc.passwd"

  _ssh_auth_rootcat() {   # cat a root-only file, escalating only when needed
    local f="$1"
    if [ -r "$f" ]; then cat "$f" 2>/dev/null; return 0; fi
    command -v sudo >/dev/null 2>&1 || return 1
    sudo -n cat "$f" 2>/dev/null
  }

  if [ -f "$SSHD_AUTH_CFG" ]; then
    # Read the two root-owned/root-only sources and record HOW each read went.
    # `|| VAR=$?` (not bare `|| true`) so a failed escalation read is
    # distinguishable from a successful read of an EMPTY file - the two must not
    # be conflated, and the script runs under `set -euo pipefail`, where a bare
    # `VAR=$(cmd)` returning non-zero would abort the whole report.
    AUTH_CFG_RC=0
    AUTH_CFG_TEXT="$(_ssh_auth_rootcat "$SSHD_AUTH_CFG")" || AUTH_CFG_RC=$?

    # Hash-file state, using the SAME emptiness semantics start-sshd.sh applies:
    # a missing OR whitespace-only file means "no password" (key-only), and both
    # are legitimately different from "present but unreadable".
    AUTH_HASH=""
    AUTH_HASHFILE_STATE="absent"
    if [ -f "$SSHD_AUTH_HASH_FILE" ]; then
      AUTH_HASHFILE_RC=0
      AUTH_HASHFILE_RAW="$(_ssh_auth_rootcat "$SSHD_AUTH_HASH_FILE")" || AUTH_HASHFILE_RC=$?
      if [ "$AUTH_HASHFILE_RC" -ne 0 ]; then
        AUTH_HASHFILE_STATE="unreadable"
      else
        AUTH_HASH="$(printf '%s' "$AUTH_HASHFILE_RAW" | tr -d '[:space:]')"
        if [ -n "$AUTH_HASH" ]; then
          AUTH_HASHFILE_STATE="hash"
        else
          AUTH_HASHFILE_STATE="empty"
        fi
      fi
    fi

    # AuthenticationMethods lines that are NOT comments: a leading '#' makes it
    # a comment, and the password state's "# no AuthenticationMethods line: ..."
    # marker must not count as the directive itself. -i because sshd accepts
    # keyword names without regard to case, so a lower-cased directive must
    # still be counted.
    AUTH_CFG_METHODS="$(printf '%s\n' "$AUTH_CFG_TEXT" | grep -ciE '^[[:space:]]*AuthenticationMethods' || true)"
    [ -n "$AUTH_CFG_METHODS" ] || AUTH_CFG_METHODS=0
    # `|| AUTH_SHADOW_FIELD=""` (not a bare assignment): `sudo -n` exits non-zero
    # when the caller may not escalate without a password, which under
    # `set -euo pipefail` would abort the entire report before either warning
    # branch. A failed read must degrade to "unverified", never kill the report.
    AUTH_SHADOW_FIELD=""
    if command -v sudo >/dev/null 2>&1; then
      AUTH_SHADOW_FIELD="$(sudo -n sh -c 'getent shadow abc' 2>/dev/null | tail -1 | cut -d: -f2)" \
        || AUTH_SHADOW_FIELD=""
    fi

    if [ "$AUTH_CFG_RC" -ne 0 ] || [ -z "$AUTH_CFG_TEXT" ]; then
      _warn "Auth State" "cannot read ${SSHD_AUTH_CFG} as $(id -un); SSH auth invariant NOT verified"
      json_add "ssh-auth" "warn" "sshd_config unreadable; auth invariant not verified" "{}"
    elif [ "$AUTH_HASHFILE_STATE" = "unreadable" ]; then
      _warn "Auth State" "${SSHD_AUTH_HASH_FILE} exists but is not readable as $(id -un); SSH auth invariant NOT verified"
      json_add "ssh-auth" "warn" "password hash file unreadable; auth invariant not verified" "{}"
    elif [ "$AUTH_HASHFILE_STATE" = "hash" ]; then
      # PASSWORD enforced for this boot. AuthenticationMethods must be ABSENT:
      # with it, a comma list would turn key+password into key AND password.
      if [ "$AUTH_CFG_METHODS" -eq 0 ] \
         && printf '%s\n' "$AUTH_CFG_TEXT" | grep -qiE '^[[:space:]]*PasswordAuthentication[[:space:]]+yes'; then
        _ok "Auth State" "password enforced: PasswordAuthentication yes, NO AuthenticationMethods line"
        json_add "ssh-auth" "ok" "password state: PasswordAuthentication yes and no AuthenticationMethods line" "{\"state\":\"password\"}"
      else
        _fail "Auth State" "password state (hash file present) but sshd_config is not key-agnostic: ${AUTH_CFG_METHODS} AuthenticationMethods line(s)/PasswordAuthentication != yes — a sequential 'publickey,password' list demands BOTH factors"
        json_add "ssh-auth" "fail" "sshd_config contradicts the password state" "{\"state\":\"password\",\"auth_methods_lines\":${AUTH_CFG_METHODS}}"
      fi
      # Hash-file vs shadow consistency: the hash that actually authenticates
      # must be the one persisted on the volume, not a stale or mangled one.
      if [ -z "$AUTH_SHADOW_FIELD" ]; then
        _warn "Auth Shadow" "cannot read /etc/shadow for abc; hash-file/shadow consistency NOT verified"
        json_add "ssh-auth-shadow" "warn" "shadow unreadable; consistency not verified" "{\"state\":\"password\"}"
      elif [ "$AUTH_SHADOW_FIELD" = "$AUTH_HASH" ]; then
        _ok "Auth Shadow" "shadow hash matches ${SSHD_AUTH_HASH_FILE}"
        json_add "ssh-auth-shadow" "ok" "shadow hash matches the hash file" "{\"state\":\"password\"}"
      else
        _fail "Auth Shadow" "shadow hash differs from ${SSHD_AUTH_HASH_FILE} (stale, mangled or empty) — the authenticating hash is not the one on the volume"
        json_add "ssh-auth-shadow" "fail" "shadow hash diverges from the hash file" "{\"state\":\"password\"}"
      fi
    else
      # KEY-ONLY enforced: no hash (absent or empty), so publickey is the only
      # method the config may permit.
      if [ "$AUTH_HASHFILE_STATE" = "empty" ]; then
        echo "   (note: ${SSHD_AUTH_HASH_FILE} is present but empty — treated as key-only, as start-sshd.sh does)"
      fi
      if [ "$AUTH_CFG_METHODS" -eq 1 ] \
         && printf '%s\n' "$AUTH_CFG_TEXT" | grep -qiE '^[[:space:]]*AuthenticationMethods[[:space:]]+publickey([[:space:]]|$)' \
         && printf '%s\n' "$AUTH_CFG_TEXT" | grep -qiE '^[[:space:]]*PasswordAuthentication[[:space:]]+no'; then
        _ok "Auth State" "key-only enforced: AuthenticationMethods publickey + PasswordAuthentication no"
        json_add "ssh-auth" "ok" "key-only state: AuthenticationMethods publickey and PasswordAuthentication no" "{\"state\":\"keyonly\"}"
      else
        _fail "Auth State" "key-only state (no hash file) but sshd_config is inconsistent: expected AuthenticationMethods publickey + PasswordAuthentication no, found ${AUTH_CFG_METHODS} AuthenticationMethods line(s)"
        json_add "ssh-auth" "fail" "sshd_config contradicts the key-only state" "{\"state\":\"keyonly\",\"auth_methods_lines\":${AUTH_CFG_METHODS}}"
      fi
      # The shadow field must be the never-matching marker, so a password
      # applied on an earlier boot cannot authenticate over any path.
      if [ -z "$AUTH_SHADOW_FIELD" ]; then
        _warn "Auth Shadow" "cannot read /etc/shadow for abc; key-only lock NOT verified"
        json_add "ssh-auth-shadow" "warn" "shadow unreadable; key-only lock not verified" "{\"state\":\"keyonly\"}"
      elif [ "$AUTH_SHADOW_FIELD" = "*" ]; then
        _ok "Auth Shadow" "shadow hash field is '*' (no password can authenticate)"
        json_add "ssh-auth-shadow" "ok" "shadow hash field is '*'" "{\"state\":\"keyonly\"}"
      else
        _fail "Auth Shadow" "key-only state but the shadow hash field is not '*' — a password from an earlier boot may still authenticate"
        json_add "ssh-auth-shadow" "fail" "shadow hash field is not '*' in key-only state" "{\"state\":\"keyonly\"}"
      fi
    fi
  else
    # openssh-server never provisioned here (start-sshd.sh not run): nothing to
    # assert, exactly as the :22 probe above is opt-out for such environments.
    echo "   (sshd not provisioned — ${SSHD_AUTH_CFG} absent, auth invariant not enforced)"
  fi

else
  echo "   (skipped)"
fi

# ── 2. Models ────────────────────────────────────────────────────────────────
section "Models"

if ! should_skip "models"; then

  # OmniRoute
  models_json=$(curl -s --max-time 5 "http://localhost:20128/v1/models" 2>/dev/null || echo '{}')
  model_count=$(echo "$models_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d.get('data',[])))" 2>/dev/null || echo "0")

  if [ "$model_count" -gt 0 ] 2>/dev/null; then
      _ok "OmniRoute" "${model_count} models available"
      json_add "models" "ok" "${model_count} models" "{\"count\":${model_count}}"
    else
      _warn "OmniRoute" "no models returned from /v1/models (may still be starting)"
      json_add "models" "warn" "no models returned (may still be booting)" "{\"count\":0}"
    fi

    # 9Router
    models_json=$(curl -s --max-time 5 "http://localhost:7352/v1/models" 2>/dev/null || echo '{}')
    model_count=$(echo "$models_json" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d.get('data',[])))" 2>/dev/null || echo "0")

    if [ "$model_count" -gt 0 ] 2>/dev/null; then
      _ok "9Router" "${model_count} models available"
      json_add "models" "ok" "${model_count} models" "{\"count\":${model_count}}"
    else
      _warn "9Router" "no models returned from /v1/models (may still be starting)"
      json_add "models" "warn" "no models returned (may still be booting)" "{\"count\":0}"
    fi

else
  echo "   (skipped)"
fi

# ── 3. Mnemon ────────────────────────────────────────────────────────────────
section "Mnemon"

if ! should_skip "mnemon"; then
  mnemon_version=$(mnemon --version 2>/dev/null || echo "not-found")
  mnemon_db=$(find "$HOME" -maxdepth 3 -name ".mnemon" -type d 2>/dev/null | head -1) || true

  if [ "$mnemon_version" != "not-found" ]; then
    _ok "Binary" "${mnemon_version}"
    json_add "mnemon:binary" "ok" "mnemon ${mnemon_version}" "{\"version\":\"${mnemon_version}\"}"
  else
    _fail "Binary" "mnemon not found in PATH"
    json_add "mnemon:binary" "fail" "mnemon binary not found" "{}"
  fi

  if [ -n "$mnemon_db" ]; then
    _ok "Database" "found at ${mnemon_db}"
    json_add "mnemon:db" "ok" "mnemon db at ${mnemon_db}" "{\"path\":\"${mnemon_db}\"}"
  else
    _warn "Database" "no .mnemon directory found (will be created on first use)"
    json_add "mnemon:db" "warn" "no .mnemon directory yet" "{}"
  fi
else
  echo "   (skipped)"
fi

# ── 4. Hermes config ─────────────────────────────────────────────────────────
section "Hermes"

if ! should_skip "hermes"; then
  if [ -f "$HERMES_CONFIG" ]; then
    cfg_model=$(yaml_get "$HERMES_CONFIG" model.default)
    [ -n "$cfg_model" ] || cfg_model=$(yaml_get "$HERMES_CONFIG" model.model)
    cfg_provider=$(yaml_get "$HERMES_CONFIG" model.provider)
    cfg_model="${cfg_model:-unknown}"
    cfg_provider="${cfg_provider:-unknown}"
    has_gateway=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "$HERMES_GATEWAY_URL" 2>/dev/null || true)
    has_gateway="${has_gateway:-000}"

    if [ -n "$cfg_model" ]; then
      _ok "Config" "model=${cfg_model}, provider=${cfg_provider:-unset}"
      cfg_model_json=$(printf "%s" "$cfg_model" | python3 -c "import json,sys; print(json.dumps(sys.stdin.read()))")
      cfg_provider_json=$(printf "%s" "$cfg_provider" | python3 -c "import json,sys; print(json.dumps(sys.stdin.read()))")
      json_add "hermes:config" "ok" "config valid: model=$cfg_model, provider=$cfg_provider" "{\"model\":${cfg_model_json},\"provider\":${cfg_provider_json}}"
    else
      _warn "Config" "model not set in config (may be fresh install)"
      json_add "hermes:config" "warn" "model not configured" "{}"
    fi

    if [ "$has_gateway" != "000" ]; then
      # 9119 is fronted by socat→9009, so BOTH the dashboard and the gateway
      # answer "200". HTTP 200 alone cannot prove the gateway is up (PR #61
      # regression: gateway never started, self-check still passed — CI
      # run 40903091557). Corroborate with `hermes gateway status` when the
      # CLI is present; demote to warning (not hard fail) if it is not.
      gw_cli_state=$(timeout 15 hermes gateway status 2>/dev/null || true)
      if printf '%s' "${gw_cli_state}" | grep -q 'Gateway is running\|"state":"running"\|✓ Gateway'; then
        _ok "Gateway" "HTTP ${has_gateway} at ${HERMES_GATEWAY_URL} + gateway process running"
        json_add "hermes:gateway" "ok" "gateway running" "{\"http_code\":${has_gateway},\"process\":\"running\"}"
      elif printf '%s' "${gw_cli_state}" | grep -q 'Gateway is not running'; then
        _fail "Gateway" "HTTP ${has_gateway} at ${HERMES_GATEWAY_URL} but gateway process is NOT running (dashboard-only 200)"
        json_add "hermes:gateway" "fail" "gateway process not running behind ${HERMES_GATEWAY_URL}" "{}"
      else
        _warn "Gateway" "HTTP ${has_gateway} at ${HERMES_GATEWAY_URL}; gateway status check inconclusive"
        json_add "hermes:gateway" "warn" "gateway status unverifiable" "{\"http_code\":${has_gateway}}"
      fi
    else
      _fail "Gateway" "no response from ${HERMES_GATEWAY_URL}"
      json_add "hermes:gateway" "fail" "gateway unreachable" "{}"
    fi
  else
    _fail "Config" "no config at ${HERMES_CONFIG}"
    json_add "hermes:config" "fail" "hermes config file not found" "{}"
  fi
else
  echo "   (skipped)"
fi

# ── 5. Disk ──────────────────────────────────────────────────────────────────
section "Disk"

if ! should_skip "disk"; then
  disk_raw=$(df /config 2>/dev/null | tail -1 || true)
  if [ -n "$disk_raw" ]; then
    disk_pct=$(echo "$disk_raw" | awk '{print $5}' | tr -d '%')
    disk_avail=$(echo "$disk_raw" | awk '{print $4}')
    # Convert to human-readable if block size is 1K
    if [[ "$disk_avail" =~ ^[0-9]+$ ]]; then
      disk_avail_gb=$(( disk_avail / 1024 / 1024 ))
      disk_total_gb=$(( $(echo "$disk_raw" | awk '{print $2}') / 1024 / 1024 ))
    else
      disk_avail_gb="$disk_avail"
      disk_total_gb="?"
    fi

    if [ "$disk_pct" -ge 95 ] 2>/dev/null; then
      _fail "Usage" "${disk_pct}% used (${disk_avail_gb}G available) — CRITICAL"
      json_add "disk" "fail" "${disk_pct}% used, ${disk_avail_gb}G free" "{\"used_pct\":${disk_pct},\"available_gb\":${disk_avail_gb}}"
    elif [ "$disk_pct" -ge "$DISK_WARN_PCT" ] 2>/dev/null; then
      _warn "Usage" "${disk_pct}% used (${disk_avail_gb}G available) — threshold: ${DISK_WARN_PCT}%"
      json_add "disk" "warn" "${disk_pct}% used, ${disk_avail_gb}G free" "{\"used_pct\":${disk_pct},\"available_gb\":${disk_avail_gb},\"threshold\":${DISK_WARN_PCT}}"
    else
      _ok "Usage" "${disk_pct}% used (${disk_avail_gb}G available)"
      json_add "disk" "ok" "${disk_pct}% used, ${disk_avail_gb}G free" "{\"used_pct\":${disk_pct},\"available_gb\":${disk_avail_gb}}"
    fi
  else
    _warn "Usage" "could not read disk stats for /config"
    json_add "disk" "warn" "df failed" "{}"
  fi
else
  echo "   (skipped)"
fi

# ── 6. Memory ────────────────────────────────────────────────────────────────
section "Memory"

if ! should_skip "memory"; then
  mem_raw=$(free -m 2>/dev/null | grep "^Mem:" || true)
  if [ -n "$mem_raw" ]; then
    mem_total=$(echo "$mem_raw" | awk '{print $2}')
    mem_used=$(echo "$mem_raw" | awk '{print $3}')
    mem_pct=$(( mem_used * 100 / mem_total ))

    if [ "$mem_pct" -ge 90 ] 2>/dev/null; then
      _warn "Usage" "${mem_pct}% used (${mem_used}M / ${mem_total}M)"
      json_add "memory" "warn" "${mem_pct}% used" "{\"used_pct\":${mem_pct},\"used_mb\":${mem_used},\"total_mb\":${mem_total}}"
    else
      _ok "Usage" "${mem_pct}% used (${mem_used}M / ${mem_total}M)"
      json_add "memory" "ok" "${mem_pct}% used" "{\"used_pct\":${mem_pct},\"used_mb\":${mem_used},\"total_mb\":${mem_total}}"
    fi
  else
    _warn "Usage" "could not read memory stats"
    json_add "memory" "warn" "free -m failed" "{}"
  fi
else
  echo "   (skipped)"
fi

# ── 7. Cron ──────────────────────────────────────────────────────────────────
section "Cron"

if ! should_skip "cron"; then
  cron_output=$(hermes cron list 2>/dev/null || true)
  cron_count=$(echo "$cron_output" | grep -c "job_id\|active\|pending\|running" 2>/dev/null || echo "0")
  if [ "$cron_count" -gt 0 ] 2>/dev/null; then
    _ok "Jobs" "${cron_count} registered"
    json_add "cron" "ok" "${cron_count} cron jobs registered" "{\"count\":${cron_count}}"
  else
    # Cron might not be available in this context — don't fail
    _ok "Jobs" "none registered (expected on fresh boot)"
    json_add "cron" "ok" "no cron jobs yet" "{\"count\":0}"
  fi
else
  echo "   (skipped)"
fi

# ── 8. Ollama ───────────────────────────────────────────────────────────────
section "Ollama"

if ! should_skip "ollama"; then
  # 1. Binary
  if command -v ollama >/dev/null 2>&1; then
    _ok "Binary" "$(ollama --version 2>/dev/null || echo 'installed')"
  else
    _fail "Binary" "ollama not in PATH"
  fi

  # 2. API responds
  OLLAMA_API=$(curl -s --max-time 5 http://localhost:11434/api/tags 2>/dev/null || echo "")
  if [ -n "$OLLAMA_API" ]; then
    _ok "API" "responding on :11434"
  else
    _fail "API" "no response from :11434"
  fi

  # 3. Model listed — retry up to 15s (server may still be scanning models)
  MODEL_LISTED=0
  for _attempt in 1 2 3 4 5; do
    MODEL_LISTED=$(ollama list 2>/dev/null | grep -c "nomic-embed-text" || true)
    [ -z "$MODEL_LISTED" ] && MODEL_LISTED=0
    [ "$MODEL_LISTED" -gt 0 ] && break
    sleep 3
  done
  if [ "$MODEL_LISTED" -gt 0 ]; then
    _ok "Model" "nomic-embed-text available"
  else
    # Filesystem fallback: check if model files exist on disk (server may be slow to load)
    MODEL_MANIFEST="$HOME/.ollama/models/manifests/registry.ollama.ai/library/nomic-embed-text/latest"
    if [ -f "$MODEL_MANIFEST" ]; then
      _warn "Model" "nomic-embed-text on disk but not listed by server (loading slow)"
    else
      _warn "Model" "nomic-embed-text not found on disk"
    fi
  fi

  # 4. Embedding generation — retry after model check (model may have loaded during retries above)
  EMBED_RESULT=""
  for _attempt in 1 2 3; do
    EMBED_RESULT=$(curl -s --max-time 30 -X POST http://localhost:11434/api/embed \
      -d '{"model":"nomic-embed-text","input":"hello world"}' 2>/dev/null || echo "")
    if echo "$EMBED_RESULT" | grep -q '"embeddings"'; then
      break
    fi
    sleep 3
  done
  if echo "$EMBED_RESULT" | grep -q '"embeddings"'; then
    EMBED_DIM=$(echo "$EMBED_RESULT" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d['embeddings'][0]))" 2>/dev/null || echo "?")
    _ok "Embedding" "generated (dim=${EMBED_DIM})"
  else
    _warn "Embedding" "failed to generate embedding (non-critical)"
  fi
else
  echo "   (skipped)"
fi

# ── 9. Herdr ─────────────────────────────────────────────────────────────────
section "Herdr"

if ! should_skip "herdr"; then
  # 1. herdr binary
  if command -v herdr >/dev/null 2>&1; then
    herdr_ver=$(herdr --version 2>/dev/null | head -1 || true)
    [ -n "$herdr_ver" ] || herdr_ver="installed"
    _ok "herdr" "$herdr_ver"
    json_add "herdr:binary" "ok" "$herdr_ver" "{}"
  else
    _fail "herdr" "herdr not in PATH"
    json_add "herdr:binary" "fail" "herdr not in PATH" "{}"
  fi

  # 2. hc binary (herdr-core with an hc symlink)
  if command -v hc >/dev/null 2>&1; then
    hc_ver=$(hc --version 2>/dev/null | head -1 || true)
    [ -n "$hc_ver" ] || hc_ver="installed"
    _ok "hc" "$hc_ver"
    json_add "hc:binary" "ok" "$hc_ver" "{}"
  else
    _fail "hc" "hc not in PATH"
    json_add "hc:binary" "fail" "hc not in PATH" "{}"
  fi
else
  echo "   (skipped)"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
section "Summary"
echo ""
if [ "$CRITICAL" -gt 0 ]; then
  echo "  ${RED}${BOLD}FAILED${NC} — ${CRITICAL} critical, ${WARNINGS} warning(s)"
  EXIT_CODE=2
elif [ "$WARNINGS" -gt 0 ]; then
  echo "  ${YELLOW}${BOLD}WARNINGS${NC} — ${WARNINGS} warning(s), 0 critical"
  EXIT_CODE=1
else
  echo "  ${GREEN}${BOLD}PASSED${NC} — all checks ok"
  EXIT_CODE=0
fi
echo ""

# ── Write JSON report ────────────────────────────────────────────────────────
rm -f "$REPORT_FILE" 2>/dev/null || true
cat > "$REPORT_FILE" <<EOF || true
{
  "timestamp": "$TIMESTAMP",
  "exit_code": $EXIT_CODE,
  "critical": $CRITICAL,
  "warnings": $WARNINGS,
  "checks": $JSON_RESULTS
}
EOF

# ── Telegram delivery (auto-discovered from Hermes config) ──────────────────
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
# Fall back to Hermes .env credential store if not set in env
if [ -z "$TELEGRAM_BOT_TOKEN" ] && [ -f "$HOME/.hermes/.env" ]; then
  TELEGRAM_BOT_TOKEN=$(grep '^TELEGRAM_BOT_TOKEN=' "$HOME/.hermes/.env" | head -1 | sed 's/^TELEGRAM_BOT_TOKEN=//' | tr -d '"' || true)
fi
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
# Fall back to TELEGRAM_HOME_CHANNEL env var (Hermes convention)
if [ -z "$TELEGRAM_CHAT_ID" ]; then
  TELEGRAM_CHAT_ID="${TELEGRAM_HOME_CHANNEL:-}"
fi
# Fall back to Hermes .env credential store
if [ -z "$TELEGRAM_CHAT_ID" ] && [ -f "$HOME/.hermes/.env" ]; then
  TELEGRAM_CHAT_ID=$(grep '^TELEGRAM_HOME_CHANNEL=' "$HOME/.hermes/.env" | head -1 | sed 's/^TELEGRAM_HOME_CHANNEL=//' | tr -d '"' || true)
fi
# Fall back to config.yaml (backward compat)
if [ -z "$TELEGRAM_CHAT_ID" ] && [ -f "$HERMES_CONFIG" ]; then
  TELEGRAM_CHAT_ID=$(grep -A10 '^telegram:' "$HERMES_CONFIG" 2>/dev/null | grep 'chat_id' | head -1 | sed 's/.*chat_id: *//' | tr -d '" ' | tr -d ' ') || true
  if [ -z "$TELEGRAM_CHAT_ID" ]; then
    TELEGRAM_CHAT_ID=$(grep -A10 '^telegram:' "$HERMES_CONFIG" 2>/dev/null | grep 'allowed_chats' | head -1 | sed 's/.*allowed_chats: *//' | tr -d '" ' | tr -d ' ') || true
  fi
fi

if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
  # Build a compact summary for Telegram
  SUMMARY="${EXIT_CODE}: "
  if [ "$CRITICAL" -gt 0 ]; then
    SUMMARY+="🔴 ${CRITICAL} critical, ${WARNINGS} warnings"
  elif [ "$WARNINGS" -gt 0 ]; then
    SUMMARY+="🟡 ${WARNINGS} warnings"
  else
    SUMMARY+="🟢 all ok"
  fi

  TEXT="*Hermes-WebTop Health Report*"
  TEXT+="\nStatus: ${SUMMARY}"
  TEXT+="\n╰ $(date -u +'%Y-%m-%d %H:%M UTC')"

  # Add critical failure details
  if [ "$CRITICAL" -gt 0 ]; then
    TEXT+="\n\n*Failures:*"
    echo "$JSON_RESULTS" | python3 -c "
import json,sys
results = json.load(sys.stdin)
for r in results:
    if r['status'] == 'fail':
        print(f'• {r[\"name\"]}: {r[\"message\"]}')
" 2>/dev/null | while IFS= read -r line; do
      TEXT+="\n${line}"
    done
  fi

  # Add warnings summary
  if [ "$WARNINGS" -gt 0 ]; then
    CRT=$CRITICAL
    echo "$JSON_RESULTS" | python3 -c "
import json,sys
results = json.load(sys.stdin)
warns = [r for r in results if r['status'] == 'warn']
if warns:
    print('\n*Warnings:*')
    for w in warns:
        print(f'• {w[\"name\"]}: {w[\"message\"]}')
" 2>/dev/null | while IFS= read -r line; do
      TEXT+="\n${line}"
    done
  fi

  # Send via Telegram Bot API
  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d "chat_id=${TELEGRAM_CHAT_ID}" \
    -d "text=${TEXT}" \
    -d "parse_mode=Markdown" \
    -d "disable_web_page_preview=true" \
    --max-time 10 >/dev/null 2>&1 && echo "  [telegram] notification sent" || echo "  [telegram] failed to send"
else
  echo "  [telegram] not configured — stdout only (set TELEGRAM_BOT_TOKEN and TELEGRAM_HOME_CHANNEL in ~/.hermes/.env)"
fi

exit "$EXIT_CODE"