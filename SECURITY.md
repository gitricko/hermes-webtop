# Security Policy

## Supported Versions

Use this section to tell people about which versions of your project are
currently being supported with security updates.

| Version | Supported          |
| ------- | ------------------ |
| 5.1.x   | :white_check_mark: |
| 5.0.x   | :x:                |
| 4.0.x   | :white_check_mark: |
| < 4.0   | :x:                |

## Reporting a Vulnerability

Use this section to tell people how to report a vulnerability.

Tell them where to go, how often they can expect to get an update on a
reported vulnerability, what to expect if the vulnerability is accepted or
declined, etc.

---

## SSH access: what is exposed, and how it is kept honest

The container runs `sshd` on its own port `22`, published on the Docker host as
**2222**. It is intended to be reachable only from your tailnet, your LAN, or
the host itself — the operator is responsible for the network layer, exactly as
with any other published port. What this project controls is what the daemon
accepts once a connection arrives.

### Authentication: key, or password — either one alone

Public-key authentication is always on (`PubkeyAuthentication yes`), and
password authentication is on whenever a password hash exists on the persistent
volume. There is **no `AuthenticationMethods` line in the password state**,
specifically so that the two are SEQUENCE-INDEPENDENT: sshd treats that
keyword's comma list as *sequential* (every listed method must succeed), so
leaving it out is what makes "the key works" and "the password works" two
standalone facts rather than two required steps. Operators must not add one.

### Where the password is — and is not — stored

| | |
|---|---|
| Stored | one sha512-crypt hash line at `/config/.ssh-host/abc.passwd` (host: `<vol>/.ssh-host/abc.passwd`), `chmod 600`, owned by the sshd user |
| Not stored | the cleartext password, anywhere in the image, in compose, or in a shell history |

A password set with plain `passwd` inside the container is **not** the supported
path: it lands in the container's writable layer, dies on every image flash, and
cannot be version-controlled. The hash file is what makes a password durable and
reviewable. Rotate it by repeating the documented `openssl passwd -6` procedure;
remove it by deleting the file — deletion is a full stop, not a preference
(see below).

### Removal is complete in both directions

`/etc/shadow` is also writable-layer state, so a password applied on an earlier
boot could otherwise keep authenticating after the hash file was removed. The
boot script therefore derives ONE password state per start and forces both of
sshd's inputs to agree with it:

- hash present → `PasswordAuthentication yes`, no `AuthenticationMethods` line,
  and /etc/shadow set to the hash from the file;
- hash absent, empty or whitespace-only → `PasswordAuthentication no`,
  `AuthenticationMethods publickey`, and the shadow field forced to `*`, the
  marker that matches no crypt output.

`*` is used rather than `passwd -l`/`usermod -L` deliberately: on this image
(OpenSSH 10.2p1, `UsePAM no`) prefixing the hash with `!` also disables
public-key authentication, which would lock the operator out of their own keys.

### Known and accepted risk

A password on a published, network-reachable port is brute-forceable. The
mitigation is architectural, not cryptographic: keep the port off the public
internet (tailnet / LAN / host only) and treat the host as the trust boundary.
If the port must be exposed publicly, do not set a password and rely on
key-only authentication instead.

### Boot-time self-check

`self-check` (also run in CI) asserts that the running configuration matches the
enforced state, so a silent regression cannot ship:

- password state → `PasswordAuthentication yes` and **zero**
  `AuthenticationMethods` lines;
- key-only state → `AuthenticationMethods publickey`,
  `PasswordAuthentication no`;
- /etc/shadow must agree with the hash file in each state (hash present and
  equal, or `*`), which is what catches a stale or mangled password.

A disagreement is a critical failure (exit 2), not a warning. If the daemon is
not provisioned at all — `openssh-server` never installed — the check asserts
nothing rather than guessing.

### Related

- Operator instructions (setup, rotate, remove): the README's "SSH access" section.
- Implementation: `docker/start-sshd.sh` (provisions keys, derives and enforces the
  state, reloads a live daemon on change) — its header documents the empirical
  tradeoffs, including why `passwd -l` is not used and why sshd is started
  detached rather than as an s6-rc service.
