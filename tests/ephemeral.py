"""Start the shipped APEs without a system loader. No persistent setup files."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import zipfile

from test import OS, ARCH, BUILDER
import hashlib

with TemporaryDirectory() as tmp:
    home = Path(tmp)
    env = dict(PATH="/usr/bin:/bin", HOME=tmp, TMPDIR=tmp, NO_COLOR="1")

    def run(app, *args, ok=True):
        proc = subprocess.run(["sh", app, *args], env=env, capture_output=True, timeout=30)
        assert (proc.returncode == 0) == ok, proc.stderr
        if app != BUILDER:
            assert b"rhun" not in (proc.stdout + proc.stderr).lower(), proc.stderr
        return proc.stdout

    installer = Path("build/elide-install.exe")
    assert b"Elide" in run(installer, "--help")
    run(installer, "--plan")
    run(installer, "--invalid", ok=False)
    run(BUILDER, "--help")
    assert not list(home.iterdir()), list(home.iterdir())

    payload = home / "archive.zip"
    with zipfile.ZipFile(payload, "w") as z:
        z.writestr("bin/hello", "example")
    raw = payload.read_bytes()
    desc, app = home / "input", home / "setup.exe"
    desc.write_text(f"Hello 1 39\n{OS} {ARCH} base default zip {len(raw)} "
                    f"{hashlib.sha256(raw).hexdigest()} https://example.org/hello.zip\n")
    run(BUILDER, desc, app)
    run(app, "--archive", payload)
    dest = home / ".Hello-1-default"
    assert set(home.iterdir()) == {payload, desc, app, dest}
    assert sorted(str(p.relative_to(dest)) for p in dest.rglob("*")) == ["bin", "bin/hello"]
    print("Builder, inspection, failed command and installation left no loader or installer state")
