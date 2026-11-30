#!/usr/bin/env python3
"""Exercise the download shim using local assets and real Ed25519 verifiers."""

import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def executable(path, script):
    path.write_text(script)
    path.chmod(0o755)


def main():
    if os.geteuid() != 0:
        raise SystemExit("Run as root, as required by the installer.")
    source = Path(__file__).resolve().parents[1] / "install.sh"
    key = Ed25519PrivateKey.generate()
    public = key.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    production_key = "17bf9997b7306e394b3ae02b92700c8e80672f5137480e2c023a59a24fbfe3d6"

    with tempfile.TemporaryDirectory(prefix="spoof-release-test-") as temp:
        root = Path(temp)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        installer = root / "install.sh"
        installer.write_text(source.read_text().replace(production_key, public.hex(), 1))
        subprocess.run(["bash", "-n", installer], check=True)
        archive = b"stub package archive"
        for arch in ("amd64", "arm64"):
            name = f"spoof-tunnel-linux-{arch}.tar.gz"
            (root / name).write_bytes(archive)
        manifest = b"".join(
            f"{hashlib.sha256(archive).hexdigest()}  {name.name}\n".encode()
            for name in sorted(root.glob("*.tar.gz"))
        )
        (root / "SHA256SUMS").write_bytes(manifest)
        signature_path = root / "SHA256SUMS.sig"

        executable(bin_dir / "curl", '''#!/usr/bin/env bash
set -eu
while (($#)); do
  case "$1" in
    https://*) name=${1##*/} ;;
    -o) shift; output=$1 ;;
  esac
  shift
done
if [[ "$name" == SHA256SUMS.sig ]]; then
  if [[ ! -f "$FIXTURES/$name" ]]; then printf 404; exit 22; fi
  printf 200
fi
cp "$FIXTURES/$name" "$output"
''')
        executable(bin_dir / "tar", '''#!/usr/bin/env bash
set -eu
name=${2##*/}
mkdir "$4/${name%.tar.gz}"
printf 'echo fixture-installed\\n' > "$4/${name%.tar.gz}/install.sh"
''')
        executable(bin_dir / "apt-get", "#!/bin/bash\necho unexpected-apt-get >&2\nexit 99\n")
        executable(bin_dir / "openssl-old", "#!/bin/bash\necho 'Usage: pkeyutl -verify -sigfile'\n")

        def verify(name, expected, message, *, legacy=False, tag="", signature=manifest):
            if signature is None:
                signature_path.unlink(missing_ok=True)
            else:
                data = b"malformed" if signature == b"malformed" else key.sign(signature).hex().encode()
                signature_path.write_bytes(data + b"\n")
            openssl = bin_dir / "openssl"
            if legacy:
                openssl.symlink_to(bin_dir / "openssl-old")
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FIXTURES=temp, SPOOF_RELEASE=tag)
            result = subprocess.run(["bash", installer], env=env, text=True, capture_output=True)
            output = result.stdout + result.stderr
            if (result.returncode == 0) != expected or message not in output or (
                ("fixture-installed" in output) != expected
            ):
                raise AssertionError(f"{name} (exit {result.returncode}):\n{output}")
            openssl.unlink(missing_ok=True)
            print(f"PASS {name}")

        verify("OpenSSL 3 accepts valid Ed25519 signature", True, "Verified Ed25519")
        verify("OpenSSL 1.1.1 CLI falls back to Python", True, "Verified Ed25519", legacy=True)
        verify("OpenSSL 3 rejects invalid signature", False, "verification failed", signature=b"wrong")
        verify("Python rejects invalid signature", False, "verification failed", legacy=True, signature=b"wrong")
        verify("malformed signature blocks installation", False, "Malformed Ed25519", signature=b"malformed")
        verify("missing signature blocks latest", False, "required Ed25519", signature=None)
        verify("missing signature blocks v0.4.4", False, "required Ed25519", tag="v0.4.4", signature=None)
        verify("pre-signing pin remains installable", True, "predates release signing", tag="v0.4.3", signature=None)


if __name__ == "__main__":
    main()
