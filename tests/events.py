"""Local installer events must describe an installation without leaking its inputs."""
import errno
import hashlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import tarfile
import time
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import zipfile

from test import ARCH, OS, BUILDER, run


class Events(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        rows = ["Example 1 39"]
        for component in ("base", "python"):
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
                for i in range(160):
                    z.writestr(f"{component}/file-{i}", b"bytes" * 4096)
            data = buf.getvalue()
            (self.root / f"PRIVATE-{component}.zip").write_bytes(data)
            prefix = "component python " if component == "python" else ""
            rows.append(f"{prefix}{OS} {ARCH} base default zip {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} https://example.invalid/{component}?sig=PRIVATE")
        (self.root / "input").write_text("\n".join(rows) + "\n")
        self.app = self.root / "app.exe"
        run(BUILDER, self.root / "input", self.app)

    def stream(self, *options, error=None, version=1):
        schema = "--events=jsonl-v2" if version == 2 else "--events=jsonl"
        p = subprocess.run(([] if os.name == "nt" else ["sh"]) + [self.app, schema, "--no-telemetry",
                            "--prefix", "PRIVATE-prefix", "--archive", "PRIVATE-base.zip", *options],
                           env=dict(os.environ, GITHUB_TOKEN="PRIVATE", INSTALLER_TELEMETRY="1"),
                           cwd=self.root, capture_output=True, text=True, timeout=45)
        # Cosmopolitan 5 returns POSIX wait status to a Win32 parent.
        status = 1 if error else 0
        self.assertEqual(p.returncode, status << 8 if OS == "windows" else status, p.stderr)
        self.assertNotIn("PRIVATE", p.stdout)
        self.assertNotIn("https:", p.stdout)
        records = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual(sum(e["event"] == "result" for e in records), 1)
        self.assertEqual(records[-1]["event"], "result")
        self.assertEqual(records[-1]["error"], error)
        self.assertEqual(records[-1]["ok"], error is None)
        open_ops, selection, last = {}, {}, 0
        for e in records:
            self.assertEqual(e["v"], version)
            self.assertGreaterEqual(e["elapsed_ms"], last)
            last = e["elapsed_ms"]
            key = e["op_id"]
            if e["event"] == "selection":
                self.assertEqual(version, 2)
                self.assertNotIn(key, selection)
                self.assertGreater(key, 0)
                selection[key] = (e["component"], e["phase"], e["total"])
                continue
            if e["event"] == "result":
                self.assertEqual(key, 0)
                self.assertFalse(open_ops)
                continue
            if e["event"] == "start":
                self.assertNotIn(key, open_ops)
                open_ops[key] = (last, None)
                if version == 2 and e["phase"] in ("download", "read"):
                    self.assertEqual(selection[key], (e["component"], e["phase"], e["total"]))
                continue
            start, update = open_ops[key]
            self.assertEqual(last - start, e["duration_ms"])
            if e["event"] == "progress":
                if update is not None:
                    self.assertGreaterEqual(last - update, 100)
                open_ops[key] = (start, last)
            else:
                self.assertIn(e["event"], ("complete", "failure"))
                del open_ops[key]
        self.assertFalse(open_ops)
        for e in records:
            if e["event"] == "complete" and e["phase"] == "verify":
                self.assertGreaterEqual(e["hash_us"], 0)
                self.assertLessEqual(e["hash_us"], (e["duration_ms"] + 1) * 1000)
        return records

    def attempt(self, *options, error=None):
        return [(e["component"], e["phase"]) for e in self.stream(*options, error=error)
                if e["event"] == "start"]

    def test_mixed_selection(self):
        overlay = self.root / "PRIVATE-python.tgz"
        with tarfile.open(overlay, "w:gz", format=tarfile.USTAR_FORMAT) as tar:
            file = tarfile.TarInfo("python/library")
            file.size = 4
            tar.addfile(file, io.BytesIO(b"test"))
        data = overlay.read_bytes()
        desc = self.root / "input"
        header, base, _ = desc.read_text().splitlines()
        desc.write_text(f"{header}\n{base}\ncomponent python {OS} {ARCH} base default tgz {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} https://example.invalid/python?sig=PRIVATE\n")
        self.app = self.root / "mixed.exe"
        run(BUILDER, desc, self.app)
        rows = self.stream(f"--with-python={overlay.name}", "--jobs=2", "--github", version=2)
        choices = [e for e in rows if e["event"] == "selection"]
        self.assertEqual([(e["component"], e["format"], e["source"], e["jobs"], e["total"]) for e in choices],
                         [("base", "zip", "local", 2, (self.root / "PRIVATE-base.zip").stat().st_size),
                          ("python", "tgz", "local", 2, len(data))])
        reads = [e for e in rows if e["event"] == "complete" and e["phase"] == "read"]
        self.assertEqual([(e["transfer_mode"], e["range_count"], e["retries"], e["transport_error"])
                          for e in reads], [("read", 0, 0, None)] * 2)
        self.assertEqual(rows[-1]["release_verification"], "absent")
        self.assertFalse(rows[-1]["trusted_attestation"])
        self.assertEqual((self.root / "PRIVATE-prefix/python/library").read_bytes(), b"test")

    def test_success(self):
        self.assertEqual(self.attempt(), [("base", phase) for phase in ("read", "verify", "extract")] +
                         [("", phase) for phase in ("stage", "publish", "install", "cleanup")])

    def test_components(self):
        starts = self.attempt("--with-python=PRIVATE-python.zip")
        self.assertEqual(starts[-5], ("python", "overlay"))
        self.assertTrue((self.root / "PRIVATE-prefix/python/file-159").exists())

    def test_mismatch(self):
        asset = self.root / "PRIVATE-base.zip"
        asset.write_bytes(b"x" * asset.stat().st_size)
        self.assertEqual(self.attempt(error="verify"), [("base", "read"), ("base", "verify"), ("", "cleanup")])
        self.assertFalse((self.root / "PRIVATE-prefix").exists())

    def test_setup(self):
        self.assertEqual(self.attempt("--jobs", "99", error="setup"), [])
        self.assertEqual(self.attempt("--github-actions", error="setup"), [])
        self.assertIn("requires --plan", run(self.app, "--json", ok=False))
        self.assertIn("Example", json.loads(run(self.app, "--plan", "--json", "--no-banner"))["name"])

    def test_blake3(self):
        # Fixed stored ZIP and its independently computed b3sum.
        data = bytes.fromhex(
            "504b0304140000000000000021000c7e7fd804000000040000000500000068656c6c6f74657374"
            "504b01021403140000000000000021000c7e7fd804000000040000000500000000000000000000"
            "0080010000000068656c6c6f504b0506000000000100010033000000270000000000")
        digest = "5609885a9be39157f8a733d8852630e1a44d62b8ece2471c935b114f6d71ec6f"
        desc = self.root / "input"
        overlay = desc.read_text().splitlines()[-1]
        desc.write_text(f"Example 1 39\n{OS} {ARCH} base default zip {len(data)} blake3:{digest} "
                        f"https://example.invalid/hello.zip\n{overlay}\n")
        app = self.root / "blake3.exe"
        run(BUILDER, desc, app)
        args = ["--plan", "--json", "--no-banner"]
        plan = json.loads(run(app, *args, "--install-digest", "blake3:" + digest))
        self.assertEqual(plan["blake3"], digest)
        self.assertNotIn("sha256", plan)
        mixed = json.loads(run(app, *args, "--with-python"))
        self.assertIn("sha256", mixed["components"][0])
        for bad in (digest, "sha256:" + digest, "blake3:" + digest.upper(), "other:" + digest):
            run(app, *args, "--install-digest", bad, ok=False)
        base = self.root / "PRIVATE-base.zip"
        base.write_bytes(data[:-1] + b"x")
        self.app = app
        self.attempt(error="verify")
        base.write_bytes(data)
        rows = self.stream("--with-python=PRIVATE-python.zip", "--trace", version=2)
        self.assertEqual([r["digest_algorithm"] for r in rows if r["event"] == "selection"],
                         ["blake3", "sha256"])
        self.assertEqual((self.root / "PRIVATE-prefix/hello").read_bytes(), b"test")
        self.assertIn("BLAKE3", run(app, "--verify-only", "--archive", base, "--trace"))
        # Cache keys include the algorithm. A bare SHA-256 entry is distinct.
        cache = self.root / "rhun-archives-v1"
        cache.mkdir()
        (cache / digest).write_bytes(b"x" * len(data))
        with patch.dict(os.environ, RUNNER_TOOL_CACHE=str(self.root)):
            args = ["--prefix", self.root / "cache-install", "--tool-cache"]
            entry = cache / ("blake3-" + digest)
            entry.write_bytes(data)
            self.assertIn("BLAKE3 verified", run(app, *args))
            entry.write_bytes(b"x" * len(data))
            args[1] = self.root / "bad-cache"
            self.assertIn("BLAKE3 mismatch", run(app, *args, ok=False))

    def test_serial_overlay(self):
        starts = self.attempt("--with-python=PRIVATE-python.zip", "--jobs=1")
        self.assertLess(starts.index(("base", "extract")), starts.index(("python", "read")))

    def test_bad_overlay(self):
        overlay = self.root / "PRIVATE-python.zip"
        overlay.write_bytes(b"x" * overlay.stat().st_size)
        self.attempt("--with-python=PRIVATE-python.zip", "--jobs=2", error="verify")
        self.assertFalse((self.root / "PRIVATE-prefix").exists())
        self.assertFalse(list(self.root.glob("*.install-*")))

    @unittest.skipIf(os.name == "nt", "POSIX named pipes")
    def test_fifo(self):
        for error, payload in ((None, "ok"), ("read", "empty"), ("read", "short"), ("read", "extra"),
                               ("verify", "corrupt"), ("cancelled", "cancel"),
                               ("install", "publish")):
            with self.subTest(payload=payload):
                self.fifo_case(error, payload)

    def fifo_case(self, error, payload):
        # Hold back the base until the overlay is fully verified. The writer
        # then changes the original overlay, including its size, before use.
        with TemporaryDirectory(dir=self.root) as work:
            root = Path(work)
            base = (self.root / "PRIVATE-base.zip").read_bytes()
            overlay = root / "python.zip"
            overlay.write_bytes((self.root / "PRIVATE-python.zip").read_bytes())
            dest = root / "install"
            source = root / "base.zip"
            os.mkfifo(source)
            log = root / "events"
            cmd = ["sh", self.app, "--prefix", dest, "--archive", source, "--jobs=2",
                   f"--with-python={overlay}", "--events=jsonl"]
            with log.open("w") as out, subprocess.Popen(cmd, stdout=out, stderr=subprocess.PIPE,
                                                        start_new_session=True) as proc:
                fd = None
                try:
                    def wait_for(kind, phase, component):
                        deadline = time.monotonic() + 15
                        while time.monotonic() < deadline:
                            for line in log.read_text().splitlines(True):
                                if not line.endswith("\n"):
                                    continue
                                e = json.loads(line)
                                if (e["event"], e["phase"], e["component"]) == (kind, phase, component):
                                    return
                            if proc.poll() is not None:
                                break
                            time.sleep(.01)
                        self.fail(log.read_text())

                    wait_for("complete", "verify", "python")
                    overlay.write_bytes(b"replaced")
                    if payload == "publish":
                        dest.mkdir()
                        (dest / "existing").write_bytes(b"kept")
                    deadline = time.monotonic() + 10
                    while fd is None:
                        try:
                            fd = os.open(source, os.O_WRONLY | os.O_NONBLOCK)
                        except OSError as exc:
                            if exc.errno != errno.ENXIO or time.monotonic() >= deadline:
                                raise
                            time.sleep(.01)
                    os.set_blocking(fd, True)
                    data = {"short": base[:-1], "extra": base + b"x",
                            "corrupt": b"x" + base[1:]}.get(payload, base)
                    with os.fdopen(fd, "wb", buffering=0) as writer:
                        fd = None
                        if payload != "empty":
                            writer.write(data[:17])
                            wait_for("progress", "verify", "base")
                        if payload == "cancel":
                            os.killpg(proc.pid, signal.SIGTERM)
                            proc.wait(timeout=5)
                        elif payload != "empty":
                            writer.write(data[17:])
                    _, stderr = proc.communicate(timeout=10)
                    self.assertEqual(proc.returncode == 0, error is None, stderr)
                finally:
                    if fd is not None:
                        os.close(fd)
                    if proc.poll() is None:
                        os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait()
            records = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertEqual(records[-1]["error"], error)
            self.assertFalse(list(root.glob("*.install-*")))
            if error is None:
                self.assertEqual((dest / "python/file-159").read_bytes(), b"bytes" * 4096)
            elif payload == "publish":
                self.assertEqual(list(dest.iterdir()), [dest / "existing"])
                self.assertEqual((dest / "existing").read_bytes(), b"kept")
                self.assertTrue(any(e["phase"] == "publish" and e["event"] == "failure" for e in records))
            else:
                self.assertFalse(dest.exists())
                self.assertFalse(any(e["phase"] == "extract" for e in records))


if __name__ == "__main__":
    unittest.main()
