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
# The script applies that hash to /etc/shadow on every boot (see section 4b);
# it never invents a password and never logs the hash.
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

# --- 4. sshd_config written at boot ----------------------------------------
# Written at boot, not baked in, because the runtime user's uid/gid are
# host-mapped (so is the group name in AuthorizedKeysFile ownership checks).
cat > "$SSHD_CONFIG" <<EOF
# Written at boot by /custom-cont-init.d/start-sshd.sh - do not edit by hand,
# it is regenerated on every container start.
Port $SSHD_PORT
AddressFamily any

# Password + key. PasswordAuthentication yes so the abc password works; keep
# PermitEmptyPasswords no and PermitRootLogin no so it is permissive, not
# reckless. Omitting the AuthenticationMethods-publickey line means the
# password path is not overridden by a key-only setting. PubkeyAuthentication yes means
# existing keys keep working alongside passwords. UsePAM no (matches the live
# container) so the shadow hash applied in 4b is consulted directly.
PermitRootLogin no
PasswordAuthentication yes
PermitEmptyPasswords no
PubkeyAuthentication yes
KbdInteractiveAuthentication yes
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

# --- 4b. Password (sha512 hash on the persistent volume) -------------------
# Apply the abc password to /etc/shadow at every boot, read from the volume.
# This is what makes the password survive a rebuild: the secret lives on /config,
# not in the image. chpasswd -e takes an ENCRYPTED hash (not cleartext), so the
# file never contains the actual password. Idempotent and safe to re-run. The
# hash is never echoed to the log. If absent/empty we do NOT invent a password
# and do NOT fail the boot - we log that `abc` is key-only until one is supplied.
if [ -s "$SSHD_PWD_HASH_FILE" ]; then
    # Lock it down in case it was ever written loose: secret material, 600 abc.
    chmod 600 "$SSHD_PWD_HASH_FILE" 2>/dev/null || true
    chown "$SSHD_USER:$SSHD_GROUP" "$SSHD_PWD_HASH_FILE" 2>/dev/null || true
    # tr strips any stray whitespace/newline so chpasswd sees exactly the hash.
    if printf '%s:%s\n' "$SSHD_USER" "$(tr -d '[:space:]' < "$SSHD_PWD_HASH_FILE")" | chpasswd -e; then
        echo "[start-sshd] applied '$SSHD_USER' password hash from $SSHD_PWD_HASH_FILE to /etc/shadow."
    else
        echo "[start-sshd] WARNING: failed to apply password hash from $SSHD_PWD_HASH_FILE; password login for '$SSHD_USER' may not work." >&2
    fi
else
    echo "[start-sshd] note: password auth is enabled but no password hash is configured at $SSHD_PWD_HASH_FILE; '$SSHD_USER' is key-only until one is supplied (see script header)."
fi

# --- 5. Start sshd detached (nohup) ----------------------------------------
# Bounded logging: the -e log below appends to a file on the persistent
# volume, which would grow without limit across restarts. At startup, keep
# only the last $SSHD_LOG_MAX_LINES lines, rewritten in place - sshd's
# O_APPEND descriptor keeps writing to the same path.
if [ -f "$SSHD_LOG" ] && [ "$(wc -l < "$SSHD_LOG" 2>/dev/null || echo 0)" -gt "$SSHD_LOG_MAX_LINES" ]; then
    tail -n "$SSHD_LOG_MAX_LINES" "$SSHD_LOG" > "${SSHD_LOG}.keep" 2>/dev/null
    cat "${SSHD_LOG}.keep" > "$SSHD_LOG"
    rm -f "${SSHD_LOG}.keep"
    echo "[start-sshd] rotated sshd log down to its last $SSHD_LOG_MAX_LINES lines."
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
if pgrep -f "$SSHD_MASTER_RE" >/dev/null 2>&1 \
   && { ss -ltn 2>/dev/null | grep -q ":${SSHD_PORT} " \
        || (echo > "/dev/tcp/127.0.0.1/${SSHD_PORT}") >/dev/null 2>&1; }; then
    echo "[start-sshd] sshd master already running and listening on port ${SSHD_PORT} (pid $(pgrep -f "$SSHD_MASTER_RE" | head -1)), leaving it alone."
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

# --- 6. Confirm it is actually listening -----------------------------------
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
echo "[start-sshd] done. user '$SSHD_USER', key + password auth; keys at $SSH_AUTH_KEYS, password hash at $SSHD_PWD_HASH_FILE."
