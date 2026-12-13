"""Start the shipped APEs without a system loader. No persistent setup files."""
import errno
import hashlib
import os
from pathlib import Path
import shutil
import signal
import subprocess
from tempfile import TemporaryDirectory
import time
import zipfile

from test import OS, ARCH, BUILDER


def interrupt(app, raw, tools, sig, *options):
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        fifo = root / "stalled.zip"
        os.mkfifo(fifo, 0o600)
        env = dict(PATH=tools, HOME=tmp, TMPDIR=tmp, NO_COLOR="1")
        # A new session gives only this invocation and its loader the signal.
        proc = subprocess.Popen(["sh", app, "--archive", fifo, *options], env=env,
                                start_new_session=True, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        writer = None
        try:
            # A writer can connect only once the installer has opened the FIFO.
            # Keep it open with a partial ZIP so the worker cannot finish by EOF.
            deadline = time.monotonic() + 15
            while writer is None:
                if proc.poll() is not None:
                    raise AssertionError(proc.communicate())
                try:
                    writer = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
                except OSError as error:
                    if error.errno != errno.ENXIO or time.monotonic() >= deadline:
                        raise
                    time.sleep(0.01)
            assert os.write(writer, raw[:256]) == 256
            assert any(root.glob("s.*/a")), "expected the bundled loader"
            payload, = root.glob("*/payload")
            assert payload.stat().st_size == len(raw)
            os.killpg(proc.pid, sig)
            stdout, stderr = proc.communicate(timeout=5)
            assert proc.returncode != 0 and b"Cancelled." in stderr, (sig, stdout, stderr)
            assert set(root.iterdir()) == {fifo}, (sig, list(root.iterdir()), stderr)
        finally:
            if writer is not None:
                os.close(writer)
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()


with TemporaryDirectory() as tmp, TemporaryDirectory() as tools:
    home = Path(tmp)
    # Exercise the embedded loader even on a host with /usr/bin/ape.
    for name in ("sh", "mktemp", "uname", "mkdir", "dd", "gzip", "mv", "chmod", "cc", "rm"):
        if path := shutil.which(name, path="/usr/bin:/bin"):
            (Path(tools) / name).symlink_to(path)
    env = dict(PATH=tools, HOME=tmp, TMPDIR=tmp, NO_COLOR="1")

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
        z.writestr("bin/hello", b"example" * 200_000)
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
    interrupt(app, raw, tools, signal.SIGINT)
    interrupt(app, raw, tools, signal.SIGTERM, "--verify-only")
    print("Interrupted installation and verification left no loader or staging files")

    # A pipe yields short reads even for a valid archive. Check both ends of
    # the exact length requirement and EOF after the final byte.
    for data in (raw, raw[:-1], raw + b"x"):
        proc = subprocess.run(["sh", app, "--verify-only", "--archive", "/dev/stdin"],
                              input=data, env=env, capture_output=True, timeout=15)
        if data == raw:
            assert proc.returncode == 0, proc.stderr
        else:
            assert proc.returncode and b"wrong archive length" in proc.stderr, proc.stderr
        assert set(home.iterdir()) == {payload, desc, app, dest}
