#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo 'Run with sudo bash install.sh' >&2; exit 1; }
[[ $(uname -s) == Linux ]] || { echo 'Linux required.' >&2; exit 1; }
case $(uname -m) in
  x86_64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo 'Supported architectures: amd64, arm64.' >&2; exit 1 ;;
esac
for cmd in curl tar sha256sum; do command -v "$cmd" >/dev/null || { echo "Install $cmd first." >&2; exit 1; }; done
asset="spoof-tunnel-linux-$arch.tar.gz"
if [[ -n "${SPOOF_RELEASE:-}" ]]; then
  [[ "$SPOOF_RELEASE" =~ ^(panel-|emad-)?v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Invalid release tag.' >&2; exit 1; }
  base="https://github.com/xemadx/spoof-tunnel/releases/download/$SPOOF_RELEASE"
else
  base='https://github.com/xemadx/spoof-tunnel/releases/latest/download'
fi
work=$(mktemp -d -t spoof-install.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
printf 'Downloading %s\n' "$asset"
curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 --proto '=https' "$base/$asset" -o "$work/$asset"

# Enforce mandatory archive checksum verification
printf 'Downloading SHA256SUMS\n'
curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 --proto '=https' "$base/SHA256SUMS" -o "$work/archive-sums" || {
  echo 'Failed to download SHA256SUMS verification file. Aborting installation.' >&2
  exit 1
}
sum=$(awk -v name="$asset" '$2 == name || $2 == "*"name { print $1 }' "$work/archive-sums")
[[ "$sum" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "Missing or invalid SHA-256 checksum for $asset in SHA256SUMS." >&2; exit 1; }
(cd "$work" && printf '%s  %s\n' "$sum" "$asset" | sha256sum -c -) || {
  echo 'Archive checksum verification failed! Downloaded package may be corrupted or modified.' >&2
  exit 1
}

# Ed25519 is available through the OpenSSL 1.1.1 library, but its pkeyutl
# command lacks -rawin. Python cryptography can use that older library.
verify_release_signature() {
  local pubkey="17bf9997b7306e394b3ae02b92700c8e80672f5137480e2c023a59a24fbfe3d6"
  local sig_hex openssl_help='' python=python3
  sig_hex=$(tr -d ' \r\n\t' < "$work/archive-sums.sig")
  if [[ ! "$sig_hex" =~ ^[a-fA-F0-9]{128}$ ]]; then
    echo 'Malformed Ed25519 signature. Aborting installation.' >&2
    exit 1
  fi

  if command -v openssl >/dev/null; then
    openssl_help=$(openssl pkeyutl -help 2>&1) || true
  fi
  if [[ "$openssl_help" == *-rawin* ]] && command -v xxd >/dev/null; then
    printf '302a300506032b6570032100%s' "$pubkey" | xxd -r -p > "$work/pubkey.der"
    printf '%s' "$sig_hex" | xxd -r -p > "$work/sig.bin"
    if ! openssl pkeyutl -verify -pubin -keyform DER -inkey "$work/pubkey.der" -rawin -in "$work/archive-sums" -sigfile "$work/sig.bin" >/dev/null; then
      echo 'Release signature verification failed. Aborting installation.' >&2
      return 1
    fi
    return
  fi

  if [[ -x /usr/bin/python3 ]]; then
    python=/usr/bin/python3
  fi
  if ! "$python" -c 'from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey' 2>/dev/null; then
    if ! command -v apt-get >/dev/null; then
      echo 'Ed25519 verification requires OpenSSL 3 with xxd, or Python 3 with cryptography.' >&2
      exit 1
    fi
    echo 'Installing python3-cryptography for Ed25519 verification.'
    apt-get update
    apt-get install -y --no-install-recommends python3-cryptography
    python=/usr/bin/python3
  fi
  "$python" - "$pubkey" "$sig_hex" "$work/archive-sums" <<'PY'
from pathlib import Path
import sys

from cryptography.exceptions import InvalidSignature, UnsupportedAlgorithm
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

try:
    key = Ed25519PublicKey.from_public_bytes(bytes.fromhex(sys.argv[1]))
    key.verify(bytes.fromhex(sys.argv[2]), Path(sys.argv[3]).read_bytes())
except InvalidSignature:
    sys.exit("Release signature verification failed. Aborting installation.")
except UnsupportedAlgorithm:
    sys.exit("Python cryptography does not support Ed25519 on this system.")
PY
}

if sig_status=$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 --proto '=https' \
  -w '%{http_code}' "$base/SHA256SUMS.sig" -o "$work/archive-sums.sig"); then
  verify_release_signature
  printf 'Verified Ed25519 release signature on SHA256SUMS\n'
elif [[ "$sig_status" == 404 && "${SPOOF_RELEASE:-}" =~ ^(panel-|emad-)?v0\.([0-3]\.[0-9]+|4\.[0-3])$ ]]; then
  # Only explicitly pinned releases that predate signing may lack a signature.
  echo 'This pinned release predates release signing.'
else
  echo 'Failed to download the required Ed25519 release signature. Aborting installation.' >&2
  exit 1
fi

tar -xzf "$work/$asset" -C "$work"
bash "$work/spoof-tunnel-linux-$arch/install.sh"
