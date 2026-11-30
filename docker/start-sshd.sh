#!/bin/bash
# start-sshd.sh - run at container boot by the s6 `init-custom-files` service
# (COPY *.sh /custom-cont-init.d/ runs every *.sh in filename-alphabetical order).
#
# Goal: make this container reachable over SSH (tailnet or LAN) instead of only
# through `docker exec`. Auth is key-based AND password-based: existing public
# keys keep working alongside a password login for `abc`. One honest note on the
# tradeoff: a password on a port reachable beyond the tailnet is brute-forceable
# - the operator chose password auth; this script just delivers it cleanly.
#
# Where the password lives: NOT in the image and NOT in docker-compose - on the
# persistent /config volume, at /config/.ssh-host/abc.passwd, a single
# sha512-crypt hash line (the output of `openssl passwd -6`), never a plaintext
# password. A rebuild keeps it; a fresh volume starts with no password, so `abc`
# is key-only until one is supplied. Set/rotate it from the Docker host against
# the mounted volume, e.g.:
#
#     openssl passwd -6 | sudo tee <vol>/.ssh-host/abc.passwd   # prompts for the password
#
# The script applies that hash to /etc/shadow on every boot (see section 5b);
# it never invents a password and never logs the hash.
#
# REMOVING the password is a full stop, in both directions. /etc/shadow lives in
# the container's writable layer, so a password that was ever applied survives a
# rebuild on its own: the generated sshd_config therefore states the real
# password state (PasswordAuthentication/KbdInteractiveAuthentication yes only
# when a hash was applied) AND the account's shadow hash field is replaced with
# the never-matching marker `*` whenever no hash was applied (usermod -p '*',
# NOT passwd -l - see below). A missing, empty, unreadable or unappliable hash
# means password login is genuinely OFF for that boot - and keys keep working.
# The log line reports exactly what was enforced.
#
# WHY NOT `passwd -l` (verified empirically on THIS image, not assumed):
# passwd -l / usermod -L prefix the stored hash with `!`, which on this image
# (OpenSSH 10.2p1, UsePAM no) ALSO blocks public-key authentication - the login
# then fails with "Permission denied (publickey,password,keyboard-interactive)"
# even for a valid authorized_keys entry. `usermod --expiredate 1` resets the
# pubkey connection outright. Setting the hash FIELD to `*` disables password
# auth while leaving the account fully valid for pubkey auth. So the lock is
# `usermod -p '*'`, and it is undone simply by applying a real hash (chpasswd
# overwrites the whole field).
#
# Live reload: a mid-container hash ADD is not only a shadow change - it also
# flips the generated sshd_config (PasswordAuthentication no -> yes). /etc/
# shadow is read at auth time, but sshd's startup options only change on a
# config reload, so a master that started key-only would keep refusing the new
# password until restarted. The enforced state is therefore recorded as one
# word in /config/.ssh-host/sshd-pwd-state ("password"/"keyonly"); a re-run that
# finds a live master whose recorded state differs from this boot's computed
# state - or whose record is missing/corrupt (treated as unknown) - SIGHUPs the
# MASTER pid only. OpenSSH takes a soft restart on SIGHUP (verified on this
# image: the master pid is unchanged and it logs "Received SIGHUP;" to the -e
# log), re-reading its config and re-binding its listener WITHOUT touching open
# sessions - so no restart, no disconnect, and no kill of session children.
# Matching state: no signal, the running master is left exactly as it is.
#
# Watching sshd: the -e log lands on the persistent volume at
# /config/.ssh-host/sshd.log (survives restarts), capped at
# $SSHD_LOG_MAX_LINES lines, rewritten in place at every start. From the Docker
# host: `tail -f <vol>/.ssh-host/sshd.log`; from inside the container:
# `tail -f /config/.ssh-host/sshd.log`.
#
# Why the cap is an in-place trim and not svlogd/rotatelogs: CHECKED, and
# neither ships in this image. `command -v svlogd rotatelogs logrotate
# newsyslog busybox` finds none of them; the shipped `logger` (util-linux) only
# forwards to the host's journal/syslog and cannot rotate or cap sshd's own
# file descriptor, and installing a rotator at boot would add a package install
# to every start. Residual risk, stated plainly: the cap is only rewritten once
# per container start, so a burst of more than $SSHD_LOG_MAX_LINES lines
# BETWEEN two starts still lands in the file until the next start - it is
# trimmed again then, and `tail -n $SSHD_LOG_MAX_LINES <log>` shows the same
# most-recent view at any time.
#
# Everything host-specific is derived at RUNTIME, not baked into the image: the
# uid/gid of `abc` is mapped from the host's PUID/PGID (501/20 on the dev host,
# 911/911 in a fresh base container), and host keys live on the persistent
# /config volume so a rebuild never rewrites them and clients never see a
# host-key-changed warning.
#
# Deliberately NOT an s6-rc service. s6-rc-compile runs in stage2 before any
# init-* oneshot, so a service dir created by this script is not in the live db,
# and the `s6-rc -u change` of the boot sequence holds the live lock for the whole
# boot - registering from here races it ("unable to take lock: Resource busy")
# and never settles. The house pattern for daemons started from these boot
# scripts is nohup + a wait loop (see start-tailscale.sh, start-hermes.sh), so
# sshd is started that way instead, idempotently, across restarts.
set -uo pipefail

echo "[start-sshd] provisioning sshd..."

# --- Config ---------------------------------------------------------------
# The sshd user. `abc` is the runtime user in this image; the NAME is stable even
# though the numeric uid/gid are host-mapped, so hardcode the name, never an id.
SSHD_USER="abc"
SSHD_GROUP="$(id -gn "$SSHD_USER" 2>/dev/null || echo users)"
SSH_HOST_KEY_DIR="/config/.ssh-host"
SSHD_CONFIG="/etc/ssh/sshd_config"
SSH_AUTH_KEYS="/config/.ssh/authorized_keys"
# Runtime marker on persistent /config: distinguishes "already provisioned" from
# "first boot on this volume", including across container restarts.
SSHD_MARKER="${SSH_HOST_KEY_DIR}/sshd-provisioned"
SSHD_LOG="/config/.ssh-host/sshd.log"
# Bounded logging cap for the -e log: at each startup only the last N lines are
# kept (rotate-or-truncate in place), so the log cannot grow unbounded across
# restarts on the persistent volume. sshd keeps writing to the same path.
SSHD_LOG_MAX_LINES=200
SSHD_PORT=22
# How to tell the listening MASTER daemon from its session children. OpenSSH
# rewrites the master's process title to `sshd: /usr/sbin/sshd -D ...` (its full
# command path + arguments), while session forks are `sshd-session: user@host`
# / `sshd-session: user [priv]` (no path). So the substring below matches the
# master but never a session child - matching the bare name `sshd` (as pidof
# does) would let a session child mask a dead master.
SSHD_MASTER_RE='sshd: /usr/sbin/sshd'
# Where the abc password hash lives (on the persistent volume): a single line,
# the output of `openssl passwd -6` - a sha512-crypt hash, never plaintext.
SSHD_PWD_HASH_FILE="${SSH_HOST_KEY_DIR}/abc.passwd"
# One-word record of the password state the RUNNING sshd master enforces
# ("password" or "keyonly"): written whenever this script hands that state to a
# live or fresh daemon (section 6). A later re-run inside the same container
# life compares this boot's computed state against it to decide whether the
# live master still holds a stale config and needs a SIGHUP reload.
SSHD_STATE_FILE="${SSH_HOST_KEY_DIR}/sshd-pwd-state"

# --- 1. Install openssh-server (idempotent) --------------------------------
if [ -x /usr/sbin/sshd ]; then
    echo "[start-sshd] openssh-server already installed, skipping apt."
else
    echo "[start-sshd] installing openssh-server..."
    export DEBIAN_FRONTEND=noninteractive
    if ! apt-get update -qq; then
        echo "[start-sshd] FATAL: apt-get update failed" >&2
        exit 1
    fi
    if ! apt-get install -y -qq openssh-server; then
        echo "[start-sshd] FATAL: openssh-server install failed" >&2
        exit 1
    fi
fi

# sshd refuses to start without its privilege-separation directory. /run is a
# fresh tmpfs on every s6 boot, so recreate it each time.
mkdir -p /run/sshd
chmod 0755 /run/sshd

# --- 2. Host keys on the persistent volume ---------------------------------
# Generate ONLY the missing key types; existing pairs are never touched. A
# rebuild of the image - or any other container from the same volume - keeps
# the SAME keys, so clients never see "REMOTE HOST IDENTIFICATION HAS
# CHANGED". (Regenerating all three when any one was missing would hand back
# the untouched types to clients as changed.)
mkdir -p "$SSH_HOST_KEY_DIR"
chmod 0755 "$SSH_HOST_KEY_DIR"
chown "$SSHD_USER:$SSHD_GROUP" "$SSH_HOST_KEY_DIR" 2>/dev/null || true

# `ssh-keygen -A -f <dir>` writes to <dir>/etc/ssh/ssh_host_* (wrong paths), so
# generate each type explicitly at the paths the rest of this script expects.
for KEY_TYPE in rsa ecdsa ed25519; do
    KEY_FILE="${SSH_HOST_KEY_DIR}/ssh_host_${KEY_TYPE}_key"
    PUB_FILE="${KEY_FILE}.pub"
    if [ ! -f "$KEY_FILE" ]; then
        echo "[start-sshd] generating missing ${KEY_TYPE} host key in $SSH_HOST_KEY_DIR."
        ssh-keygen -q -t "$KEY_TYPE" -N '' -C "hermes-webtop-host" \
            -f "$KEY_FILE" </dev/null
    elif [ ! -f "$PUB_FILE" ]; then
        # Only the public half is missing (a half-finished write); derive it
        # from the private key instead of generating a new pair.
        echo "[start-sshd] regenerating missing ${KEY_TYPE} public host key from the private key."
        ssh-keygen -y -f "$KEY_FILE" > "$PUB_FILE"
    fi
done

# Permissions every boot - the volume may have been written by another uid, and
# sshd rejects a group/world-readable private key. Per-file so one missing
# type never skips the others.
for KEY_TYPE in rsa ecdsa ed25519; do
    KEY_FILE="${SSH_HOST_KEY_DIR}/ssh_host_${KEY_TYPE}_key"
    [ -f "$KEY_FILE" ] || continue
    chmod 600 "$KEY_FILE"
    [ -f "${KEY_FILE}.pub" ] && chmod 644 "${KEY_FILE}.pub"
    chown "$SSHD_USER:$SSHD_GROUP" "$KEY_FILE" 2>/dev/null || true
done

# sshd reads its host keys from /etc/ssh, which apt owns. Copy (not symlink) so
# /etc/ssh keeps a normal apt-managed layout while the authoritative keys stay
# on the persistent volume.
for KEY_TYPE in rsa ecdsa ed25519; do
    SRC="${SSH_HOST_KEY_DIR}/ssh_host_${KEY_TYPE}_key"
    DST="/etc/ssh/ssh_host_${KEY_TYPE}_key"
    [ -f "$SRC" ] || continue
    install -m 600 -o root -g root "$SRC" "$DST"
    [ -f "${SRC}.pub" ] && install -m 644 -o root -g root "${SRC}.pub" "${DST}.pub"
done

# --- 3. Authorized keys (never clobber) ------------------------------------
# Where the captain pastes their public key. Created empty when absent; an
# existing file is left exactly as it is.
mkdir -p /config/.ssh
if [ ! -f "$SSH_AUTH_KEYS" ]; then
    echo "[start-sshd] creating empty $SSH_AUTH_KEYS (paste your public key here)."
    : > "$SSH_AUTH_KEYS"
fi
chmod 700 /config/.ssh
chmod 600 "$SSH_AUTH_KEYS"
chown "$SSHD_USER:$SSHD_GROUP" /config/.ssh "$SSH_AUTH_KEYS"

# --- 4. Decide the password state ONCE, before writing sshd_config ----------
# Single source of truth for this boot. A hash that is missing, empty,
# whitespace-only or unreadable means password auth is OFF - and OFF must mean
# OFF in the /etc/shadow sense too, because /etc/shadow persists across rebuilds
# and a password applied on an earlier boot would otherwise keep working after
# the hash was removed. The state is computed from the hash file itself, not
# from whether a hash was applied before, so this boot's config always matches
# this boot's account.
SSHD_PWD_HASH=""
SSHD_PASSWORD_AUTH=0
if [ -f "$SSHD_PWD_HASH_FILE" ] && [ -r "$SSHD_PWD_HASH_FILE" ]; then
    # tr strips stray whitespace/newline so a whitespace-only file counts as
    # empty (chpasswd would get nothing to apply anyway).
    SSHD_PWD_HASH="$(tr -d '[:space:]' < "$SSHD_PWD_HASH_FILE" 2>/dev/null || true)"
    if [ -n "$SSHD_PWD_HASH" ]; then
        SSHD_PASSWORD_AUTH=1
    else
        echo "[start-sshd] $SSHD_PWD_HASH_FILE exists but holds no hash (empty/whitespace); treating password auth as OFF." >&2
    fi
fi
if [ "$SSHD_PASSWORD_AUTH" -eq 1 ]; then
    # Secret material: 600, owned by the sshd user. Locked down in case it was
    # ever written loose.
    chmod 600 "$SSHD_PWD_HASH_FILE" 2>/dev/null || true
    chown "$SSHD_USER:$SSHD_GROUP" "$SSHD_PWD_HASH_FILE" 2>/dev/null || true
fi

# --- 5. sshd_config written at boot (from the state decided in 4) -----------
# Written at boot, not baked in, because the runtime user's uid/gid are
# host-mapped (so is the group name in AuthorizedKeysFile ownership checks).
# It has to be written BEFORE the password is applied below (5b), because the
# config's password lines are fixed once and sshd -t validates them here; 5b
# then enforces the same state on /etc/shadow. The lines are the written record
# of the state decided in 4: PasswordAuthentication/KbdInteractiveAuthentication
# yes when a hash applies, and no/no/AuthenticationMethods publickey when it
# does not. The config itself must prove the state - a log line alone proves
# nothing, and sshd would honour a stale `yes`.
if [ "$SSHD_PASSWORD_AUTH" -eq 1 ]; then
    SSHD_PASSWORD_AUTH_LINE="PasswordAuthentication yes"
    SSHD_KBD_INTERACTIVE_LINE="KbdInteractiveAuthentication yes"
    SSHD_AUTH_METHODS_LINE="# no AuthenticationMethods line: publickey AND password are both accepted"
else
    SSHD_PASSWORD_AUTH_LINE="PasswordAuthentication no"
    SSHD_KBD_INTERACTIVE_LINE="KbdInteractiveAuthentication no"
    SSHD_AUTH_METHODS_LINE="AuthenticationMethods publickey"
fi
cat > "$SSHD_CONFIG" <<EOF
# Written at boot by /custom-cont-init.d/start-sshd.sh - do not edit by hand,
# it is regenerated on every container start.
Port $SSHD_PORT
AddressFamily any

# Password state for THIS boot was decided in section 4 of start-sshd.sh from
# the hash file itself; these lines record it. PasswordAuthentication yes means
# a hash applied in 5b; no + AuthenticationMethods publickey means none did.
# Keep PermitEmptyPasswords no and PermitRootLogin no either way - permissive,
# not reckless. PubkeyAuthentication yes is unconditional: existing keys keep
# working with or without a password (disabling the password in 5b replaces the
# shadow hash FIELD, it does not touch the account, so pubkey auth still works).
# UsePAM no (matches the live container) so the shadow hash applied in 5b is
# consulted directly.
PermitRootLogin no
$SSHD_PASSWORD_AUTH_LINE
PermitEmptyPasswords no
PubkeyAuthentication yes
$SSHD_KBD_INTERACTIVE_LINE
$SSHD_AUTH_METHODS_LINE
UsePAM no
AllowUsers $SSHD_USER
AuthorizedKeysFile $SSH_AUTH_KEYS
UseDNS no

# Authoritative host keys live on the persistent volume; the copies under
# /etc/ssh (step 2 above) are what the daemon reads.
HostKey /etc/ssh/ssh_host_rsa_key
HostKey /etc/ssh/ssh_host_ecdsa_key
HostKey /etc/ssh/ssh_host_ed25519_key

# Modern sshd (>=7.5) has no UsePrivilegeSeparation option - privsep is
# mandatory and its unprivileged user ships with the package. StrictModes yes
# makes sshd refuse a wrongly-permissioned authorized_keys.
StrictModes yes
MaxAuthTries 6

LogLevel VERBOSE
PidFile /run/sshd.pid
PrintMotd no
AcceptEnv LANG LC_*
Subsystem sftp /usr/lib/openssh/sftp-server
X11Forwarding no
# The desktop is already exposed over the web stack; no need to tunnel it here.
AllowTcpForwarding no
AllowAgentForwarding no
EOF
chmod 600 "$SSHD_CONFIG"

# Fail the boot loudly rather than rendering SSH unusable and moving on.
if ! /usr/sbin/sshd -t -f "$SSHD_CONFIG"; then
    echo "[start-sshd] FATAL: sshd config validation failed" >&2
    exit 1
fi

# --- 5b. Password (sha512 hash on the persistent volume) -------------------
# Enforce the state decided in section 4: /etc/shadow must agree with the
# sshd_config written above, in BOTH directions.
#
#   hash applied  -> PasswordAuthentication yes in the config, password set on
#                    the account. This is what makes the password survive a
#                    rebuild: the secret lives on /config, not in the image.
#                    chpasswd -e takes an ENCRYPTED hash (not cleartext), so the
#                    file never contains the actual password. Idempotent and
#                    safe to re-run. The hash is never echoed to the log.
#   no hash       -> PasswordAuthentication no in the config AND the shadow hash
#                    field set to `*`, because /etc/shadow is part of the
#                    container's writable layer and would otherwise keep
#                    authenticating the password that was applied on some
#                    earlier boot. The log line reports what was actually
#                    enforced.
#
# Disabling the password is `usermod -p '*'`: the shadow hash FIELD becomes
# the never-matching marker `*`, so no password can authenticate over ANY path,
# while the account itself stays valid and public-key auth keeps working (both
# verified on this image; `passwd -l`'s `!` prefix also blocks pubkey there and
# would lock the operator out, so it is deliberately NOT used).
if [ "$SSHD_PASSWORD_AUTH" -eq 1 ]; then
    if printf '%s:%s\n' "$SSHD_USER" "$SSHD_PWD_HASH" | chpasswd -e; then
        # chpasswd overwrites the whole hash field, so this also clears the `*`
        # marker left by a boot where no hash was present: re-adding a password
        # fully restores password login, so no marker can outlive its reason.
        echo "[start-sshd] applied '$SSHD_USER' password hash from $SSHD_PWD_HASH_FILE to /etc/shadow; password authentication ENABLED."
    else
        # Never continue in a half-applied state: the config says `yes` while
        # the account may hold a stale or unusable hash. Fail the boot loudly.
        echo "[start-sshd] FATAL: chpasswd -e failed for '$SSHD_USER' from $SSHD_PWD_HASH_FILE; refusing to continue with a half-applied password state." >&2
        exit 1
    fi
else
    # No usable hash for this boot: make the shadow hash field `*` so a password
    # applied on an earlier boot cannot authenticate through any path.
    if usermod -p '*' "$SSHD_USER" >/dev/null 2>&1; then
        echo "[start-sshd] no password hash at $SSHD_PWD_HASH_FILE; password authentication DISABLED for '$SSHD_USER' (PasswordAuthentication no, AuthenticationMethods publickey, shadow hash field set to '*' - public-key login unaffected)."
    else
        # Fall back to writing shadow directly: same effect, and /etc/shadow is a
        # plain file this script already owns the semantics of.
        if sed -i "s|^${SSHD_USER}:[^:]*:|${SSHD_USER}:*:|" /etc/shadow 2>/dev/null; then
            echo "[start-sshd] no password hash at $SSHD_PWD_HASH_FILE; password authentication DISABLED for '$SSHD_USER' (shadow hash field set to '*' via direct shadow edit)."
        else
            echo "[start-sshd] FATAL: could not disable password auth for '$SSHD_USER' (no hash at $SSHD_PWD_HASH_FILE); a previously applied password may still be live in /etc/shadow." >&2
            exit 1
        fi
    fi
fi

# --- 6. Start sshd detached (nohup) ----------------------------------------
# Bounded logging: the -e log below appends to a file on the persistent
# volume, which would grow without limit across restarts. Keep only the last
# $SSHD_LOG_MAX_LINES lines, rewritten in place, UNCONDITIONALLY (not only when
# the file already exceeds the cap) - sshd's O_APPEND descriptor keeps writing
# to the same path. Why a trim and not svlogd/rotatelogs, plus the residual
# risk: see the header note under 'Watching sshd'.
if [ -f "$SSHD_LOG" ]; then
    tail -n "$SSHD_LOG_MAX_LINES" "$SSHD_LOG" > "${SSHD_LOG}.keep" 2>/dev/null
    cat "${SSHD_LOG}.keep" > "$SSHD_LOG"
    rm -f "${SSHD_LOG}.keep"
    echo "[start-sshd] trimmed sshd log to its last $SSHD_LOG_MAX_LINES lines."
fi

# Which state THIS run just wrote into $SSHD_CONFIG (section 5) and enforced on
# /etc/shadow (section 5b): "password" or "keyonly". It is recorded next to the
# host keys so the NEXT run can tell whether a live master still holds a stale
# config.
if [ "$SSHD_PASSWORD_AUTH" -eq 1 ]; then
    SSHD_STATE_THIS_BOOT="password"
else
    SSHD_STATE_THIS_BOOT="keyonly"
fi

# Idempotent: skip startup ONLY when the master daemon is alive AND actually
# listening on the port. Matching the bare name `sshd` is wrong: OpenSSH
# session children (`sshd-session: ...`) keep running after the master dies,
# so a re-run with open sessions could mask a dead listener and leave SSH
# unreachable for new connections. OpenSSH rewrites the master's process title
# to `sshd: /usr/sbin/sshd -D ...` (see $SSHD_MASTER_RE); session children are
# `sshd-session: ...`, so that pattern matches the master and its full command
# path + arguments but never a session child. We additionally require the port
# to be listening, so re-running after the master died (crash or kill, sessions
# still open) launches a fresh master and restores access for new connections.
SSHD_MASTER_PID="$(pgrep -f "$SSHD_MASTER_RE" | head -1 || true)"
SSHD_LISTENING=0
if ss -ltn 2>/dev/null | grep -q ":${SSHD_PORT} " \
   || (echo > "/dev/tcp/127.0.0.1/${SSHD_PORT}") >/dev/null 2>&1; then
    SSHD_LISTENING=1
fi
if [ -n "$SSHD_MASTER_PID" ] && [ "$SSHD_LISTENING" -eq 1 ]; then
    # A live master is holding the port. It started with whatever config the
    # container had AT ITS START; /etc/shadow changes apply at auth time, but
    # this run may have rewritten sshd_config with a different password state
    # (a hash added since the master came up is the canonical case). Compare
    # this run's state against the state recorded for the running master; a
    # difference - or a missing/corrupt record (a master started before this
    # feature existed) - means the master's options are stale, so reload it in
    # place: SIGHUP makes OpenSSH take a soft restart (verified on this image:
    # the master PID is unchanged and it logs "Received SIGHUP; restarting." to
    # the -e log), re-reading its config and re-binding the listener WITHOUT
    # killing open sessions - a kill/restart would not survive that promise.
    SSHD_RECORD_STATE="$(tr -d '[:space:]' < "$SSHD_STATE_FILE" 2>/dev/null || true)"
    case "$SSHD_RECORD_STATE" in
        password|keyonly) ;;
        *) SSHD_RECORD_STATE="unknown" ;;
    esac
    if [ "$SSHD_RECORD_STATE" = "$SSHD_STATE_THIS_BOOT" ]; then
        echo "[start-sshd] sshd master already running and listening on port ${SSHD_PORT} (pid $SSHD_MASTER_PID, state '$SSHD_RECORD_STATE'), leaving it alone."
    else
        echo "[start-sshd] sshd master (pid $SSHD_MASTER_PID) still holds state '$SSHD_RECORD_STATE', this run enforces '$SSHD_STATE_THIS_BOOT'; SIGHUP to soft-restart it (open sessions survive)."
        # Baseline the 'Received SIGHUP' line count so an old HUP from a
        # previous run cannot confirm this one. (grep -c prints 0 and exits
        # non-zero on no match, so normalize to a plain 0 instead of ||-ing a
        # second 0 in.)
        SSHD_HUP_MARKERS_BEFORE="$(grep -c 'Received SIGHUP' "$SSHD_LOG" 2>/dev/null)"
        [ -n "$SSHD_HUP_MARKERS_BEFORE" ] || SSHD_HUP_MARKERS_BEFORE=0
        kill -HUP "$SSHD_MASTER_PID" 2>/dev/null || true
        SSHD_RELOADED=0
        for _ in 1 2 3 4 5; do
            sleep 1
            SSHD_HUP_MARKERS_NOW="$(grep -c 'Received SIGHUP' "$SSHD_LOG" 2>/dev/null)"
            [ -n "$SSHD_HUP_MARKERS_NOW" ] || SSHD_HUP_MARKERS_NOW=0
            [ "$SSHD_HUP_MARKERS_NOW" -gt "$SSHD_HUP_MARKERS_BEFORE" ] && { SSHD_RELOADED=1; break; }
        done
        if [ "$SSHD_RELOADED" -eq 1 ] && kill -0 "$SSHD_MASTER_PID" 2>/dev/null; then
            echo "[start-sshd] reload confirmed: sshd logged 'Received SIGHUP' in $SSHD_LOG and master pid $SSHD_MASTER_PID is still alive; live master now enforces '$SSHD_STATE_THIS_BOOT'."
        else
            echo "[start-sshd] WARNING: SIGHUP sent to pid $SSHD_MASTER_PID but no fresh 'Received SIGHUP' line (or a live master) appeared within 5s; the master may have died - a new one will start on the next run." >&2
        fi
    fi
else
    echo "[start-sshd] starting sshd on port $SSHD_PORT..."
    mkdir -p "$(dirname "$SSHD_LOG")"
    # -D keeps it in the foreground (nohup provides the detachment), -e sends the
    # log to stderr, which this redirect captures. The log lives on /config so
    # it survives a container restart (capped at $SSHD_LOG_MAX_LINES per
    # startup, see above).
    nohup /usr/sbin/sshd -D -e -f "$SSHD_CONFIG" >> "$SSHD_LOG" 2>&1 &
    disown
    echo "[start-sshd] sshd launched (pid $!); logging to $SSHD_LOG."
fi

# First-ever boot has no state file: writing it now establishes the record the
# reload check above relies on. A fresh master started in the else branch
# enforces exactly this run's config, so the write is unconditionally safe.
if [ -w "$(dirname "$SSHD_STATE_FILE")" ] 2>/dev/null; then
    printf '%s\n' "$SSHD_STATE_THIS_BOOT" > "$SSHD_STATE_FILE"
    chown "$SSHD_USER:$SSHD_GROUP" "$SSHD_STATE_FILE" 2>/dev/null || true
fi

# --- 7. Confirm it is actually listening -----------------------------------
SSHD_UP=0
for ATTEMPT in $(seq 1 15); do
    if ss -ltn 2>/dev/null | grep -q ":${SSHD_PORT} " \
       || (echo > "/dev/tcp/127.0.0.1/${SSHD_PORT}") >/dev/null 2>&1; then
        echo "[start-sshd] sshd listening on port $SSHD_PORT (confirmed after ${ATTEMPT}s)."
        SSHD_UP=1
        break
    fi
    sleep 1
done

if [ "$SSHD_UP" -eq 0 ]; then
    echo "[start-sshd] WARNING: sshd not confirmed on port $SSHD_PORT within 15s;" \
         "check $SSHD_LOG." >&2
    echo "[start-sshd] done."
    exit 1
fi

# crash-safety note: sshd is started detached here, not supervised by s6, so it
# does not restart itself if it dies. Restart paths: `docker restart` (this
# script runs again), or re-running /custom-cont-init.d/start-sshd.sh by hand
# - the master check above relaunches it even with session children still open.
touch "$SSHD_MARKER"
chown "$SSHD_USER:$SSHD_GROUP" "$SSHD_MARKER" 2>/dev/null || true
if [ "$SSHD_PASSWORD_AUTH" -eq 1 ]; then
    echo "[start-sshd] done. user '$SSHD_USER', key + password auth; keys at $SSH_AUTH_KEYS, password hash at $SSHD_PWD_HASH_FILE."
else
    echo "[start-sshd] done. user '$SSHD_USER', key-only auth (password authentication disabled for this boot); keys at $SSH_AUTH_KEYS, password hash at $SSHD_PWD_HASH_FILE."
fi
