"""Sign the verified descriptor with an explicitly selected GnuPG primary key."""
import os
from pathlib import Path
import re
import sys
import subprocess
import tempfile

fingerprint = os.environ.get("RHUN_SIGNING_FINGERPRINT", "").upper()
if not re.fullmatch("[A-F0-9]{40}", fingerprint):
    raise SystemExit("Set RHUN_SIGNING_FINGERPRINT to the full v4 RSA primary fingerprint")

builder = ["sh", "build/rhun.exe"]
gpg = ["gpg", "--no-options", "--batch"]
out = Path("build/demo-signed" if sys.argv[1:] == ["--demo"] else "build/signed")
out.mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(dir=out) as work:
    tmp = Path(work)
    key = tmp / "release.gpg"
    descriptor = tmp / "elide.run"
    signature = tmp / "elide.run.sig"
    installer = tmp / "elide-install.exe"
    subprocess.run([*gpg, "--output", key, "--export", fingerprint], check=True)
    subprocess.run([*builder, "--prepare", key, "build/verified.rhun", descriptor], check=True)
    subprocess.run([*gpg, "--local-user", fingerprint + "!", "--digest-algo", "SHA256",
                    "--output", signature, "--detach-sign", descriptor], check=True)
    subprocess.run([*gpg, "--verify", signature, descriptor], check=True)
    subprocess.run([*builder, "--seal", key, descriptor, signature, installer], check=True)
    subprocess.run([*builder, "--verify", key, installer], check=True)
    for path in (key, descriptor, signature, installer):
        path.replace(out / path.name)
print(out / "elide-install.exe")
