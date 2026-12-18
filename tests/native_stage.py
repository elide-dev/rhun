"""Test the actual signed stage on macOS and Windows with inert payloads."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

from native_descriptor import signing_key
from test import ARCH, BUILDER, OS, run


def exercise(root):
    scratch = root / "private & temp"
    scratch.mkdir()
    tool = root / "rhun.exe"
    shutil.copyfile(BUILDER, tool)
    tool.chmod(0o700)
    payload = root / "unsigned file"
    data = b"This is neither an executable nor an installer."
    payload.write_bytes(data)
    sha = hashlib.sha256(data).hexdigest()
    formats = {"macos": ("pkg", "dmg"), "windows": ("msi", "exe")}[OS]
    pin = "AB12CD34EF" if OS == "macos" else "a" * 64
    kind = "team" if OS == "macos" else "sha256"
    text = ("Fixture 1 39\ninteractive on\nquestion path ZIP path question\n"
            "question confirm Open setup?\n")
    requirement = "windows>=10.0.17763 " if OS == "windows" else ""
    for fmt in formats:
        member = " Example Setup.app" if fmt == "dmg" else ""
        text += (f"{OS} {ARCH} base {fmt} {requirement}{fmt} {len(data)} {sha} https://example.invalid/app.{fmt}\n"
                 f"publisher {kind} {pin}{member}\n")
        if OS == "windows":
            text += (f"windows {ARCH} base future-{fmt} windows>=99.0.1 {fmt} {len(data)} {sha} https://example.invalid/future.{fmt}\n"
                     f"publisher {kind} {pin}\n")
    source, desc, app = (root / name for name in ("release.rhun", "elide.run", "setup.exe"))
    source.write_bytes(text.encode())
    with signing_key(root) as (key, sign):
        run(tool, "--prepare", key, source, desc)
        run(tool, "--seal", key, desc, sign(desc), app)

    def stage(*args, error=None):
        env = dict(os.environ, CI="true", TMPDIR=str(scratch), TEMP=str(scratch), TMP=str(scratch),
                   RHUN_NATIVE_MODE="launch", RHUN_NATIVE_PATH="forged", DO_NOT_TRACK="1")
        cmd = ([] if OS == "windows" else ["sh"]) + [app, *args]
        result = subprocess.run(cmd, env=env, cwd=root, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=60)
        assert not list(scratch.glob("install-*")), list(scratch.iterdir())
        if error:
            assert result.returncode and error in result.stderr, (cmd, result)
        else:
            assert result.returncode == 0, (cmd, result)
        return result.stdout, result.stderr

    help_page, _ = stage("--help")
    assert "--allow-native" in help_page and "--list-files" not in help_page
    for fmt in formats:
        flag = "--" + fmt
        plan, err = stage(flag, "--dry-run", "--json", "--archive", "absent", "--allow-native")
        assert "Checking native" not in err
        view = json.loads(plan)
        assert view["signed"] and view["sha256"] == sha and view["format"] == fmt
        assert view["inventory"] is view["destination"] is view["integration"] is None
        if OS == "windows":
            assert view["windows_minimum"] == "10.0.17763" and view["libc"] is None
            _, err = stage("--future-" + fmt, "--allow-native", "--archive", payload,
                           error="requires Windows 99.0.1 or newer (found Windows")
            assert "Checking native publisher" not in err
        native = view["native"]
        assert native["publisher"] == pin and native["may_request_elevation"]
        assert native["requires_flag"] == "--allow-native"
        assert native["member"] == ("Example Setup.app" if fmt == "dmg" else None)
        plain, _ = stage(flag, "--plan")
        assert pin in plain and native["action"] in plain and "approval" in plain
        assert "ZIP" not in plain and "Destination:" not in plain
        out, err = stage(flag, "--preview", "--plain")
        assert "graphical installer" in out and "Extracting" not in err
        stage(flag, "--require-attestation", "--plan", error="provenance")
        stage(flag, "--strict-ci", "--plan", error="requires a portable archive")
        stage(flag, "--strict-ci", "--verify-only", "--archive", payload, error="requires a portable archive")
        stage(flag, "--archive", "absent", error="--allow-native")
        for options in (["--prefix", "dest"], ["--add-path"], ["--shell", "sh"], ["--register"],
                        ["--list-files"], ["--mbps", "2"]):
            stage(flag, "--allow-native", *options, error="ZIP options")
        payload.write_bytes(b"x" * len(data))
        _, err = stage(flag, "--allow-native", "--archive", payload, error="SHA-256 mismatch")
        assert "Checking native" not in err
        payload.write_bytes(data)
        for mode in ("--allow-native", "--verify-only"):
            out, err = stage(flag, mode, "--archive", payload, error="native publisher verification failed")
            assert "Checking native publisher" in err and "exited with code" not in err
            assert "Installed" not in out
        assert not (root / "dest").exists()
    if OS == "macos":
        from ui import terminal
        output = terminal(app, ["--interactive", "--allow-native", "--dmg", "--archive", payload],
                          dict(HOME=str(root), TMPDIR=str(scratch)), answers=b"n\n")
        assert b"Example Setup.app" in output and b"Open setup?" in output and b"Cancelled" in output
        assert b"ZIP path question" not in output and b"Reading" not in output
        assert not list(scratch.iterdir())
    print(f"{OS} {ARCH} passed native plan, approval, rejection and cleanup checks")


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        exercise(Path(directory).resolve())
