"""Hold back a signed Zstandard suffix until extraction has started."""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
from tempfile import TemporaryDirectory
import time
import unittest

from native_descriptor import signing_key
from tar import archive, DATA, zstd_frame
from test import ARCH, BUILDER, OS, run


@unittest.skipIf(os.name == "nt", "POSIX named pipes")
class Overlap(unittest.TestCase):
    def test_signed_frames(self):
        raw = archive(link=None)
        split = raw.index(DATA) + 8192
        first = zstd_frame(raw[:split])
        last = zstd_frame(raw[split:])
        with TemporaryDirectory() as directory:
            root = Path(directory)
            desc, exe, prepared = (root / name for name in ("input", "app.exe", "prepared"))
            desc.write_text(
                f"Example 1 39\n{OS} {ARCH} base default tzst {len(first + last)} "
                f"{hashlib.sha256(first + last).hexdigest()} https://example.invalid/test.tzst\n"
                f"prefix-sha256 {len(first)} {hashlib.sha256(first).hexdigest()}\n")
            with signing_key(root) as (key, sign):
                run(BUILDER, "--prepare", key, desc, prepared)
                run(BUILDER, "--seal", key, prepared, sign(prepared), exe)
            source = root / "input.tzst"
            source.write_bytes(first + last)
            for jobs in (1, 2):
                dest = root / str(jobs)
                run(exe, "--strict-ci", "--archive", source, "--prefix", dest,
                    "--jobs", str(jobs), "--events=jsonl-v2")
                self.assertEqual((dest / "bin/tool").read_bytes(), DATA)
            for case in ("ok", "prefix", "suffix", "cancel"):
                with self.subTest(case=case):
                    self.pipe(root, exe, first, last, case)

    def pipe(self, root, exe, first, last, case):
        source = root / (case + ".tzst")
        os.mkfifo(source)
        dest = root / case
        log = root / (case + ".log")
        cmd = ["sh", exe, "--prefix", dest, "--archive", source, "--strict-ci",
               "--jobs=2", "--events=jsonl-v2"]
        with log.open("w") as out, subprocess.Popen(cmd, stdout=out, stderr=subprocess.PIPE,
                                                    start_new_session=True) as proc:
            try:
                def wait_for(phase):
                    deadline = time.monotonic() + 8
                    while time.monotonic() < deadline and proc.poll() is None:
                        if any(json.loads(line)["phase"] == phase for line in
                               log.read_text().splitlines(True) if line.endswith("\n")):
                            return
                        time.sleep(.01)
                    self.fail(log.read_text())

                wait_for("read")
                with source.open("wb", buffering=0) as writer:
                    writer.write(first if case != "prefix" else bytes([first[0] ^ 1]) + first[1:])
                    if case == "prefix":
                        proc.wait(timeout=5)
                    else:
                        wait_for("extract")
                        self.assertFalse(dest.exists())
                        if case == "cancel":
                            os.killpg(proc.pid, signal.SIGTERM)
                            proc.wait(timeout=5)
                        else:
                            writer.write(last if case == "ok" else last[:-1] + b"x")
                _, stderr = proc.communicate(timeout=10)
                self.assertEqual(proc.returncode == 0, case == "ok", stderr)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
        records = [json.loads(line) for line in log.read_text().splitlines()]
        self.assertEqual(records[-1]["ok"], case == "ok")
        if case == "prefix":
            self.assertNotIn("extract", [record["phase"] for record in records])
        self.assertEqual(dest.exists(), case == "ok")
        self.assertFalse(list(root.glob("*.install-*")))
        if case == "ok":
            self.assertEqual((dest / "bin/tool").read_bytes(), DATA)


if __name__ == "__main__":
    unittest.main()
