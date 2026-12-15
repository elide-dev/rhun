"""Authenticated transfer into a private tar tree, using real signed stages."""
import hashlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import tarfile
import tempfile
import time
import unittest

from tar import zstd_frame
from test import ARCH, OS, BUILDER, run

CHUNK = 4 << 20


def sha(data):
    return hashlib.sha256(data).hexdigest()


@unittest.skipIf(os.name == "nt", "uses a POSIX FIFO and signals")
class Chunks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.env = dict(os.environ, GNUPGHOME=tmp.name)
        cls.addClassCleanup(subprocess.run, ["gpgconf", "--kill", "gpg-agent"], env=cls.env)
        cls.gpg("--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
                "Test <test@example.invalid>", "rsa2048", "sign", "0")
        cls.key = cls.root / "test.gpg"
        cls.key.write_bytes(cls.gpg("--export"))
        cls.body = b"abcdefgh" * (CHUNK // 2 + 31)
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w") as tar:
            info = tarfile.TarInfo("data")
            info.size = len(cls.body)
            tar.addfile(info, io.BytesIO(cls.body))
        cls.payload = zstd_frame(raw.getvalue())
        cls.pins = [sha(cls.payload[i:i+CHUNK]) for i in range(0, len(cls.payload), CHUNK)]

    @classmethod
    def gpg(cls, *args):
        return subprocess.check_output(["gpg", "--batch", "--no-options", *args],
                                       env=cls.env, stderr=subprocess.PIPE)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=self.root)
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.src = self.work / "src.tzst"
        self.dest = self.work / "app"
        self.exe = self.work / "test.exe"

    def package(self, pins=None, digest=None, signed=True, invalid=False):
        desc = self.work / "test.rhun"
        desc.write_text(f"Test 1 39\nmanifest .files\n{OS} {ARCH} base default tzst {len(self.payload)} "
                        f"{digest or sha(self.payload)} https://example.invalid/test.tzst\n"
                        f"chunks-sha256 {' '.join(self.pins if pins is None else pins)}\n")
        if not signed or invalid:
            run(BUILDER, desc, self.exe, ok=not invalid)
            return
        unsigned = self.work / "test.run"
        run(BUILDER, "--prepare", self.key, desc, unsigned)
        self.gpg("--digest-algo", "SHA256", "--detach-sign", unsigned)
        run(BUILDER, "--seal", self.key, unsigned, self.work / "test.run.sig", self.exe)

    def command(self, jobs=2):
        return ["sh", self.exe, "--archive", self.src, "--prefix", self.dest,
                f"--jobs={jobs}", "--events=jsonl-v2"]

    def test_invalid_table(self):
        for pins in ([], self.pins[:-1], self.pins + self.pins, ["X" * 64] + self.pins[1:]):
            self.package(pins=pins, invalid=True)

    def check_failure(self, error, first=False):
        self.dest.mkdir()
        (self.dest / "keep").write_text("original")
        self.src.write_bytes(self.payload)
        p = subprocess.run(self.command(), capture_output=True, timeout=30)
        self.assertNotEqual(p.returncode, 0)
        events = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual(events[-1]["error"], error, p.stderr)
        if first:
            self.assertFalse(any(e["phase"] == "extract" for e in events))
        self.assertEqual(list(self.dest.iterdir()), [self.dest / "keep"])
        self.assertEqual((self.dest / "keep").read_text(), "original")
        self.assertFalse(list(self.work.glob("app.install-*")))

    def test_first_chunk(self):
        self.package(["0" * 64] + self.pins[1:])
        self.check_failure("verify", first=True)

    def test_bad_middle_chunk(self):
        self.package(self.pins[:1] + ["0" * 64] + self.pins[2:])
        self.check_failure("verify")

    def test_bad_final_digest(self):
        self.package(digest="0" * 64)
        self.check_failure("verify")

    def test_decoder_stops_producer(self):
        self.payload = b"bad!" + self.payload[4:]
        self.package([sha(self.payload[:CHUNK])] + self.pins[1:])
        self.check_failure("extract")

    def serial(self, signed, jobs):
        self.package(signed=signed)
        self.src.write_bytes(self.payload)
        p = subprocess.run(self.command(jobs), capture_output=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        phases = [(e["event"], e["phase"]) for e in map(json.loads, p.stdout.splitlines())]
        self.assertLess(phases.index(("complete", "verify")), phases.index(("start", "extract")))
        self.assertEqual((self.dest / "data").read_bytes(), self.body)

    def test_unsigned(self):
        self.serial(False, 2)

    def test_one_job(self):
        self.serial(True, 1)

    def stalled(self, cancel):
        self.package()
        os.mkfifo(self.src)
        log = self.work / "events"
        with log.open("wb") as out, subprocess.Popen(self.command(), stdout=out, stderr=subprocess.PIPE,
                                                     start_new_session=True) as p:
            try:
                with self.src.open("wb") as pipe:
                    pipe.write(self.payload[:CHUNK])
                    pipe.flush()
                    deadline = time.monotonic() + 15
                    while not any(f.stat().st_size for f in self.work.glob("app.install-*/tree/data")):
                        if time.monotonic() > deadline or p.poll() is not None:
                            self.fail(log.read_text())
                        time.sleep(.01)
                    self.assertFalse(self.dest.exists())
                    if cancel:
                        os.killpg(p.pid, signal.SIGTERM)
                        p.wait(timeout=10)
                    else:
                        pipe.write(self.payload[CHUNK:])
                p.wait(timeout=30)
            finally:
                if p.poll() is None:
                    os.killpg(p.pid, signal.SIGKILL)
        events = [json.loads(line) for line in log.read_text().splitlines()]
        self.assertEqual(events[-1]["error"], "cancelled" if cancel else None, events[-1])
        self.assertFalse(list(self.work.glob("app.install-*")))
        if cancel:
            self.assertFalse(self.dest.exists())
        else:
            self.assertEqual((self.dest / "data").read_bytes(), self.body)
            phases = [(e["event"], e["phase"]) for e in events]
            self.assertLess(phases.index(("start", "extract")), phases.index(("complete", "read")))
            self.assertLess(phases.index(("complete", "verify")), phases.index(("start", "publish")))

    def test_overlap(self):
        self.stalled(False)

    def test_cancel(self):
        self.stalled(True)


if __name__ == "__main__":
    unittest.main()
