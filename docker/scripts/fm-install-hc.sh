#!/usr/bin/env bash
# fm-install-hc.sh - install the pinned, verified hc CLI from herdr-core.
#
# Single owner of the exact hc version, release tarball URL, and SHA-256 pins.
# Never installs a floating latest.
#
# Usage:
#   fm-install-hc.sh <destination-directory>
#
# Pins hc 0.1.23 (herdr-core release tarball), verified against
# https://releases.herdr.dev/core/0.1.23/manifest.json (flat JSON:
# targets."<os>-<arch>".url / .sha256). Selects the host OS/arch target,
# downloads with a bounded max size, verifies SHA-256 before install, then
# refuses to finish unless the extracted herdr-core binary reports the exact
# pin version. Installs as <destination>/herdr-core plus an `hc` symlink.
set -eu

# Exact pin - change only with a re-verified manifest matrix.
FM_HC_VERSION=0.1.23
# Bounded download ceiling (bytes). The largest 0.1.23 tarball is ~3.5 MB.
FM_HC_MAX_BYTES=40000000

die() {
  printf 'fm-install-hc.sh: %s\n' "$*" >&2
  exit 1
}

DESTINATION=${1:?usage: fm-install-hc.sh <destination-directory>}

os=$(uname -s)
arch=$(uname -m)
case "${os}-${arch}" in
  Linux-x86_64)
    TARGET=linux-x86_64
    SHA256=c2779a183d8dae5183e08a3492b7fcb24e95d5da26386428365a884a9c02066d
    ;;
  Linux-aarch64|Linux-arm64)
    TARGET=linux-aarch64
    SHA256=7ea2d4a3ed1d5b8b93331f72666aabf6e219dc73c1791a84ab4ff4a6ef93483d
    ;;
  Darwin-arm64)
    TARGET=macos-aarch64
    SHA256=42627cb9328d181b80aaa82f64e4f404fd7df12f9f8c723269d7208d5ea76d09
    ;;
  Darwin-x86_64)
    TARGET=macos-x86_64
    SHA256=e0fb56a1ed6209bfff082ad78344e2b5847fbe3122db55df355d5bbb4c2a8e33
    ;;
  *)
    die "unsupported platform ${os}-${arch}; hc targets are linux/macos x86_64 and aarch64"
    ;;
esac

TARBALL="herdr-core-${TARGET}.tar.gz"
URL="https://releases.herdr.dev/core/${FM_HC_VERSION}/${TARBALL}"
TMP=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fm-hc.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

printf 'fm-install-hc.sh: downloading %s from %s\n' "$TARBALL" "$URL" >&2
# --fail: HTTP errors; --location: follow redirects; --max-filesize: bound.
curl -fsSL --max-filesize "$FM_HC_MAX_BYTES" "$URL" -o "$TMP/$TARBALL" \
  || die "download failed for $URL (bounded at $FM_HC_MAX_BYTES bytes)"

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA256=$(sha256sum "$TMP/$TARBALL" | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL_SHA256=$(shasum -a 256 "$TMP/$TARBALL" | awk '{print $1}')
else
  die "need sha256sum or shasum to verify the hc tarball"
fi

[ "$ACTUAL_SHA256" = "$SHA256" ] || die "checksum mismatch for $TARBALL (expected $SHA256, got $ACTUAL_SHA256)"

tar -xzf "$TMP/$TARBALL" -C "$TMP" herdr-core \
  || die "could not extract herdr-core from $TARBALL"

mkdir -p "$DESTINATION"
install -m 0755 "$TMP/herdr-core" "$DESTINATION/herdr-core"
ln -sf herdr-core "$DESTINATION/hc"

# Post-install version gate (no floating latest).
installed_version=$("$DESTINATION/herdr-core" --version 2>/dev/null | awk '{print $2; exit}')
[ "$installed_version" = "$FM_HC_VERSION" ] \
  || die "installed hc version is '${installed_version:-<empty>}', expected exact pin $FM_HC_VERSION"

printf 'fm-install-hc.sh: installed hc %s (herdr-core) to %s\n' \
  "$installed_version" "$DESTINATION/hc" >&2
"$DESTINATION/herdr-core" --version
