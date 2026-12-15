"""Sign the same release with independently pinned Rhun builders and test the new verifier."""
import argparse
import errno
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
from tempfile import TemporaryDirectory
import time
import zipfile

from native_descriptor import signing_key
from test import ARCH, BUILDER, OS

COMMAND = [] if os.name == "nt" else ["/bin/sh"]
ALL = "--trusted-stages=0.7,0.8,0.9,0.10,current"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def check(root, history):
    scratch = root / "temp with spaces"
    scratch.mkdir()
    env = dict(os.environ, TMPDIR=str(scratch), TEMP=str(scratch), TMP=str(scratch))

    def call(*args, builder=BUILDER, data=b"", rejected=False):
        command = [*COMMAND, builder, *args]
        p = subprocess.run(command, input=data, capture_output=True, timeout=45, env=env)
        assert (p.returncode != 0) == rejected, (command, p.returncode, p.stdout, p.stderr)
        if rejected:
            assert not p.stdout and b"OpenPGP signature and stage" not in p.stderr, p
        assert not list(scratch.iterdir()), list(scratch.iterdir())
        return p.stdout

    manifest = json.loads(call("--stage-manifest"))
    assert manifest["v"] == 1
    stages = {r["stage_version"]: r for r in manifest["stages"]}
    assert list(stages) == ["0.7", "0.8", "0.9", "0.10", "0.11"]
    assert [r["event_schemas"] for r in stages.values()] == [[], [1], [1, 2], [1, 2], [1, 2]]
    assert {"sha256", "blake3", "component-digest", "strict-ci", "expect-release",
            "release-bundle", "allow-origin"} <= set(stages["0.9"]["capabilities"])
    tools = {}
    if history:
        for version in ("0.7", "0.8", "0.9", "0.10"):
            exe = (history / f"rhun-{version}.exe").resolve()
            # Fail before invoking any downloaded fixture generator.
            if sha(exe.read_bytes()) != stages[version]["builder_sha256"]:
                raise SystemExit(f"Untrusted builder fixture at {exe}")
            if os.name != "nt":
                exe.chmod(0o700)
            tools[version] = exe
    tools["0.11"] = BUILDER

    source = root / "app.rhun"
    archive = root / "payload.zip"
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr("hello.txt", b"Rhun")
    payload = archive.read_bytes()
    overlay = b"Python"
    source.write_bytes((f"App 1.2 39\n{OS} {ARCH} base default zip {len(payload)} {sha(payload)} "
                        "https://example.invalid/app.zip\n"
                        f"component python {OS} {ARCH} base default zip {len(overlay)} {sha(overlay)} "
                        "https://example.invalid/python.zip\n").encode())
    unsigned = root / "unsigned.exe"
    call(source, unsigned)
    with signing_key(root) as (key, sign):
        wrong = root / "wrong.gpg"
        other = bytearray(key.read_bytes())
        other[40] ^= 1
        wrong.write_bytes(other)
        for version, builder in tools.items():
            record = stages[version]
            message = root / f"release-{version}.run"
            setup = root / f"setup {version}.exe"
            call("--prepare", key, source, message, builder=builder)
            call("--seal", key, message, sign(message), setup, builder=builder)
            original = setup.read_bytes()
            with zipfile.ZipFile(setup) as z:
                n = z.getinfo("elide.run").header_offset
                assert n == record["stage_bytes"]
                assert z.read("elide.run") == b"# rhun-v1 stage-sha256=" + sha(original[:n]).encode() + b"\n" + source.read_bytes()
                signature = z.read("elide.run.sig")
            normalized = bytearray(original[:n])
            for pos in record["key_offsets"]:
                assert normalized[pos:pos+32] == b"Rhun-v1-keyslot-19e72d642e5b4eea"
                assert int.from_bytes(normalized[pos+40:pos+48], "little") == n
                assert normalized[pos+48:pos+64] == key.read_bytes()[:16]
                normalized[pos+40:pos+608] = bytes(568)
            assert sha(normalized) == record["template_sha256"]
            result = json.loads(call("--verify", key, setup, ALL, "--json"))
            assert result == {"v": 1, "stage": record, "stage_sha256": sha(original[:n])}
            pin = "sha256:" + record["template_sha256"]
            call("--verify", key, setup, "--trusted-stages", pin)
            call("--verify", key, setup, "--trusted-stages", "sha256:" + "0" * 64, rejected=True)
            call("--verify", key, setup, "--min-stage", "0.8", rejected=version == "0.7")
            call("--verify", key, setup, "--trusted-stages=0.7,0.8", rejected=version in ("0.9", "0.10", "0.11"))
            call("--verify", key, setup, rejected=version != "0.11")
            call("--verify", key, setup, "--current-policy", rejected=True)
            call("--run", wrong, setup, ALL, "--", "--version", rejected=True)
            call("--run-stdin", key, "--", "--version", data=original, rejected=version != "0.11")
            assert call("--run", key, setup, ALL, "--", "--version").strip() == b"App 1.2"
            assert call("--run-stdin", key, ALL, "--", "--version", data=original).strip() == b"App 1.2"
            options = ["--plan", "--json", "--prefix", "a path with spaces"]
            plan = json.loads(call("--run", key, setup, ALL, "--", *options))
            assert plan["signed"] and plan["destination"] == options[-1]
            pinned = ["--install-digest", sha(payload), "--with-python"]
            call("--run", key, setup, ALL, "--", *options, *pinned, rejected=True)
            call("--run-stdin", key, ALL, "--", "--with-python", f"--install-digest={sha(payload)}",
                 *options, data=original, rejected=True)
            for mode in ("--run", "--run-stdin"):
                args = [mode, key, setup] if mode == "--run" else [mode, key]
                data = original if mode == "--run-stdin" else b""
                args.extend([ALL, "--current-policy", "--"])
                call(*args, *options, data=data, rejected=True)
                plan = json.loads(call(*args, "--strict-ci", *options, data=data))
                assert plan["signed"] and plan["sha256"] == sha(payload)
                call(*args, "--strict-ci", *options, *pinned, data=data, rejected=True)
                plan = json.loads(call(*args, "--strict-ci", *options, *pinned,
                                       f"--component-digest=python:sha256:{sha(overlay)}", data=data))
                assert plan["components"][0]["sha256"] == sha(overlay)
            if version in ("0.7", "0.8"):
                for flag in ("--strict-ci", "--expect-release=a/b@v1.2", "--component-digest=x",
                             "--allow-origin=https://example.invalid", "--events=jsonl-v2"):
                    call("--run", key, setup, ALL, "--", flag, "--version", rejected=True)
            # Damage both slices, each publisher slot, the signed descriptor,
            # detached signature, and the final ZIP directory independently.
            for offset in [120, n - 200, *(i + 80 for i in record["key_offsets"]),
                           original.index(source.read_bytes()), original.index(signature) + 90,
                           original.rindex(b"elide.run.sig")]:
                changed = bytearray(original)
                changed[offset] ^= 1
                call("--run-stdin", key, ALL, "--", "--version", data=changed, rejected=True)
            for invalid in (original[:-1], original + b"x"):
                call("--run-stdin", key, ALL, "--current-policy", "--", "--strict-ci", "--version",
                     data=invalid, rejected=True)
            # A prior successful check never authorizes the same pathname later.
            call("--verify", key, setup, ALL)
            replacement = root / "replacement.exe"
            replacement.write_bytes(unsigned.read_bytes())
            replacement.replace(setup)
            call("--run", key, setup, ALL, "--", "--version", rejected=True)
            call("--run", key, setup, ALL, "--current-policy", "--", "--strict-ci", "--version", rejected=True)
            setup.write_bytes(original)
            print(f"Verified stage {version} with both launch modes and rejected tampering")

        for policy in ("--trusted-stages=0.6,current", "--trusted-stages=current,current",
                       "--trusted-stages=", "--min-stage=0.7,0.8", "--min-stage=0.12"):
            call("--verify", key, setup, policy, rejected=True)
        call("--verify", key, setup, ALL, "--min-stage=0.8", rejected=True)
        if os.name != "nt":
            swap_and_cancel(root, setup, key, unsigned, env)
            assert not list(scratch.iterdir()), list(scratch.iterdir())


def swap_and_cancel(root, setup, key, unsigned, env):
    # Replace the caller's pathname while the verifier is still waiting for
    # EOF. Reopening it for launch would now run an unsigned executable.
    path = root / "changing.exe"
    os.mkfifo(path)
    command = [*COMMAND, BUILDER, "--run", key, path, "--", "--plan", "--json"]
    with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
        with path.open("wb") as writer:
            writer.write(setup.read_bytes())
            writer.flush()
            unsigned.replace(path)
        stdout, stderr = p.communicate(timeout=30)
        assert p.returncode == 0 and json.loads(stdout)["signed"], (stdout, stderr)

    # Stop a process waiting on a local stream. The launcher must wait for
    # its child and remove every private executable before returning.
    fifo = root / "stalled.zip"
    os.mkfifo(fifo)
    dest = root / "cancelled"
    command = [*COMMAND, BUILDER, "--run", key, setup, "--", "--prefix", dest, "--archive", fifo]
    with subprocess.Popen(command, env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
        try:
            deadline = time.monotonic() + 15
            while True:
                try:
                    fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
                    break
                except OSError as error:
                    if error.errno != errno.ENXIO or time.monotonic() >= deadline or p.poll() is not None:
                        raise
                    time.sleep(.02)
            try:
                os.write(fd, b"PK")
                os.killpg(p.pid, signal.SIGTERM)
                _, stderr = p.communicate(timeout=10)
                assert p.returncode != 0 and b"Cancelled." in stderr, stderr
            finally:
                os.close(fd)
        finally:
            if p.poll() is None:
                os.killpg(p.pid, signal.SIGKILL)
                p.wait()
        assert not dest.exists() and not list(root.glob("*.install-*"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history", type=Path, help="Directory containing rhun-0.7.exe, rhun-0.8.exe, rhun-0.9.exe and rhun-0.10.exe")
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        check(Path(tmp).resolve(), args.history)
