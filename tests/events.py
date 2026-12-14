"""Local installer events must describe an installation without leaking its inputs."""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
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

    def attempt(self, *options, error=None):
        p = subprocess.run(([] if os.name == "nt" else ["sh"]) + [self.app, "--events=jsonl", "--no-telemetry",
                            "--prefix", "PRIVATE-prefix", "--archive", "PRIVATE-base.zip", *options],
                           env=dict(os.environ, GITHUB_TOKEN="PRIVATE", INSTALLER_TELEMETRY="1"),
                           cwd=self.root, capture_output=True, text=True, timeout=45)
        # Cosmopolitan 5 returns POSIX wait status to a Win32 parent.
        status = 1 if error else 0
        self.assertEqual(p.returncode, status << 8 if OS == "windows" else status, p.stderr)
        self.assertNotIn("PRIVATE", p.stdout)
        records = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual(records[-1]["event"], "result")
        self.assertEqual(records[-1]["error"], error)
        self.assertEqual(records[-1]["ok"], error is None)
        open_ops, starts, last = {}, [], 0
        for e in records:
            self.assertEqual(e["v"], 1)
            self.assertGreaterEqual(e["elapsed_ms"], last)
            last = e["elapsed_ms"]
            key = e["op_id"]
            if e["event"] == "result":
                self.assertEqual(key, 0)
                self.assertFalse(open_ops)
                continue
            if e["event"] == "start":
                self.assertNotIn(key, open_ops)
                open_ops[key] = (last, None)
                starts.append((e["component"], e["phase"]))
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
        return starts

    def test_success(self):
        self.assertEqual(self.attempt(), [("base", phase) for phase in ("read", "verify", "extract")] +
                         [("", "install")])

    def test_components(self):
        starts = self.attempt("--with-python=PRIVATE-python.zip")
        self.assertEqual(starts[-2:], [("python", "overlay"), ("", "install")])
        self.assertTrue((self.root / "PRIVATE-prefix/python/file-159").exists())

    def test_mismatch(self):
        asset = self.root / "PRIVATE-base.zip"
        asset.write_bytes(b"x" * asset.stat().st_size)
        self.assertEqual(self.attempt(error="verify"), [("base", "read"), ("base", "verify")])
        self.assertFalse((self.root / "PRIVATE-prefix").exists())

    def test_setup(self):
        self.assertEqual(self.attempt("--jobs", "99", error="setup"), [])
        self.assertEqual(self.attempt("--github-actions", error="setup"), [])
        self.assertIn("requires --plan", run(self.app, "--json", ok=False))
        self.assertIn("Example", json.loads(run(self.app, "--plan", "--json", "--no-banner"))["name"])


if __name__ == "__main__":
    unittest.main()
