"""Generate a demo installer with a fresh test-only signing identity."""
import os
import subprocess
import sys
from tempfile import TemporaryDirectory

with TemporaryDirectory() as home:
    env = dict(os.environ, GNUPGHOME=home)
    gpg = ["gpg", "--no-options", "--batch"]
    try:
        subprocess.run([*gpg, "--pinentry-mode", "loopback", "--passphrase", "",
                        "--quick-generate-key", "Rhun Test Only <test@example.invalid>",
                        "rsa3072", "sign", "0"], env=env, check=True)
        keys = subprocess.check_output([*gpg, "--with-colons", "--list-keys"], env=env, text=True)
        env["RHUN_SIGNING_FINGERPRINT"] = next(
            row.split(":")[9] for row in keys.splitlines() if row.startswith("fpr:"))
        subprocess.run([sys.executable, "scripts/sign.py", "--demo"], env=env, check=True)
    finally:
        subprocess.run(["gpgconf", "--kill", "gpg-agent"], env=env, check=True)
