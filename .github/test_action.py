"""Run from the repository root after building. Add --act for a full composite run."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

BUILDER = Path("build/rhun.exe").resolve()
SOURCE = Path("examples/elide.rhun").resolve()
SCRIPT = Path(".github/rhun.py").resolve()


def invoke(root, mode, source, *, ok=True, **inputs):
    result = root / "outputs"
    result.unlink(missing_ok=True)
    env = {"PATH": os.environ["PATH"], "HOME": str(root), "GITHUB_OUTPUT": str(result),
           "RHUN_MODE": mode, "RHUN_SOURCE": str(source), "RHUN_BUILDER": str(BUILDER)}
    env.update({"RHUN_" + k.upper(): str(v) for k, v in inputs.items()})
    p = subprocess.run([sys.executable, "-I", SCRIPT], cwd=root, env=env,
                       capture_output=True, text=True)
    if not ok:
        assert p.returncode and not result.exists(), p
        return
    assert p.returncode == 0, p
    values = dict(row.split("=", 1) for row in result.read_text().splitlines())
    output = Path(values["path"])
    assert output.is_absolute()
    assert values["sha256"] == hashlib.sha256(output.read_bytes()).hexdigest()
    return output


def signed(root):
    key = root / "release.gpg"

    def gpg(*args):
        return subprocess.check_output(["gpg", "--no-options", "--homedir", root, "--batch",
                                        *args], stderr=subprocess.PIPE)
    try:
        gpg("--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
            "Rhun action test <test@example.invalid>", "rsa2048", "sign", "0")
        key.write_bytes(gpg("--export"))
        prepared = invoke(root, "prepare", SOURCE, public_key=key)
        gpg("--digest-algo", "SHA256", "--detach-sign", prepared)
        sig = prepared.with_suffix(".run.sig")
        installer = invoke(root, "seal", prepared, public_key=key, signature=sig)
        assert invoke(root, "verify", installer, public_key=key) == installer
        with installer.open("ab") as f:
            f.write(b"extra")
        invoke(root, "verify", installer, public_key=key, ok=False)
    finally:
        subprocess.run(["gpgconf", "--homedir", root, "--kill", "gpg-agent"], check=True)


def composite():
    with TemporaryDirectory() as tmp:
        for name in ("action.yml", ".github/rhun.py", ".github/action-test.yml",
                     "examples/elide.rhun", "build/rhun.exe", "build/elide-install.exe"):
            dst = Path(tmp) / name
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(name, dst)
        subprocess.run(["act", "workflow_dispatch", "--action-offline-mode",
                        "--workflows", ".github/action-test.yml", "--bind", "--network=none",
                        "-P", "ubuntu-latest=python:3.13-slim-bookworm", "--pull=false",
                        "--container-daemon-socket", "-"], cwd=tmp, check=True)


with TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    output = "test dir/$(touch unexpected).exe"
    unsigned = invoke(root, "build", SOURCE, output=output,
                      expected=hashlib.sha256(BUILDER.read_bytes()).hexdigest())
    assert unsigned == root / output and not (root / "unexpected").exists()
    assert unsigned.read_bytes() == Path("build/elide-install.exe").read_bytes()
    invoke(root, "build", SOURCE, output=output, ok=False)
    invoke(root, "build", SOURCE, output="evil\npath=another", ok=False)
    invoke(root, "build", SOURCE, expected="0" * 64, ok=False)
    invoke(root, "build", SOURCE, public_key="key.gpg", ok=False)
    invoke(root, "seal", SOURCE, public_key="key.gpg", ok=False)
    invoke(root, "unknown", SOURCE, ok=False)
    signed(root)

if "--act" in sys.argv:
    composite()
print("Rhun GitHub Action tests passed")
