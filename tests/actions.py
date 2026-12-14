"""Check the real Actions renderer offline. --hosted displays a successful run."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

from native_descriptor import signing_key
from test import ARCH, BUILDER, OS, run


HOSTED = "--hosted" in sys.argv


class Actions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.base = cls.root / "base.zip"
        cls.python = cls.root / "python.zip"
        cls.signed = cls.root / "signed.exe"
        cls.unsigned = cls.root / "unsigned.exe"
        cls.attested = cls.root / "attested.exe"
        desc = cls.root / "release"
        lines = ["Product_Kit 2.1 39"]
        for path, component in ((cls.base, ""), (cls.python, "component python ")):
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr(f"bin/{path.stem}", path.stem * 600_000)
            data = path.read_bytes()
            lines.append(f"{component}{OS} {ARCH} base default zip {len(data)} "
                         f"{hashlib.sha256(data).hexdigest()} "
                         f"https://example.invalid/{path.name}?token=PRIVATE%0A::notice::")
        desc.write_bytes(("\n".join(lines) + "\n").encode())
        run(BUILDER, desc, cls.unsigned)
        with signing_key(cls.root) as (key, sign):
            prepared = cls.root / "elide.run"
            run(BUILDER, "--prepare", key, desc, prepared)
            run(BUILDER, "--seal", key, prepared, sign(prepared), cls.signed)
            verified = cls.root / "attested.run"
            run(BUILDER, "--prepare", key, "examples/elide.rhun", verified)
            run(BUILDER, "--seal", key, verified, sign(verified), cls.attested)

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.dest = self.home / "PRIVATE-%0A-__title__"
        self.summary = self.home / "summary.md"
        self.summary.write_text("Wrapper output")

    def install(self, *flags, signed=True, ok=True, python=None, actions=True):
        cmd = [] if os.name == "nt" else ["sh"]
        cmd.append(self.signed if signed else self.unsigned)
        if actions:
            cmd.append("--github-actions")
        cmd.extend(["--no-telemetry", "--prefix", self.dest, "--archive", self.base,
                    f"--with-python={python or self.python}", *flags])
        env = dict(os.environ, HOME=str(self.home), GITHUB_ACTIONS="true",
                   GITHUB_STEP_SUMMARY=str(self.summary), GITHUB_TOKEN="PRIVATE",
                   NO_COLOR="1", CI="true")
        p = subprocess.run(cmd, capture_output=True, env=env, timeout=30)
        self.assertEqual(p.returncode == 0, ok, p.stderr)
        log = p.stdout.decode()
        if actions:
            self.assertEqual(p.stderr, b"")
            self.assertNotRegex(log, r"PRIVATE|example.invalid|::notice::|##\[|\x1b|\r")
            self.assertLess(len(log.splitlines()), 35)
        return log

    def groups(self, log, error=False):
        opened = False
        titles = []
        for line in log.splitlines()[:-1]:
            if line.startswith("::group::"):
                self.assertFalse(opened)
                opened = True
                titles.append(line.removeprefix("::group::"))
            elif line == "::endgroup::":
                self.assertTrue(opened)
                opened = False
            else:
                self.assertTrue(opened)
                self.assertNotIn("::", line)
        self.assertFalse(opened)
        expected = ["📦 Read archives", "🔏 Verify"]
        if not error or "⚡ Install" in titles:
            expected.append("⚡ Install")
        self.assertEqual(titles, expected)
        result = log.splitlines()[-1]
        self.assertEqual(result.startswith("::error "), error)
        self.assertIn(f"Product_Kit 2.1 · {OS}-{ARCH} · base, python", result)
        self.assertRegex(result, r"\d+ ms")

    def test_signed_python(self):
        if HOSTED:
            self.summary = Path(os.environ["GITHUB_STEP_SUMMARY"])
        prior = self.summary.read_bytes()
        log = self.install("--trace")
        self.groups(log)
        self.assertIn("✅ Installed", log)
        for name in ("base", "python"):
            self.assertEqual((self.dest / "bin" / name).read_text(), name * 600_000)
        data = self.summary.read_bytes()
        self.assertTrue(data.startswith(prior))
        summary = data[len(prior):].decode()
        self.assertIn("### ✅ Installed `Product_Kit 2.1", summary)
        self.assertIn("<details>\n<summary>Timing and verification</summary>", summary)
        self.assertIn("| overlay | `python` |", summary)
        self.assertTrue(summary.rstrip().endswith("</details>"))
        self.assertNotRegex(summary, r"PRIVATE|example.invalid|::|##\[|\x1b|\r")
        for expected in ("OpenPGP verified", "2 of 2 verified", "Upstream provenance — Not verified"):
            self.assertIn(expected, log)
            self.assertIn(expected, summary)
        if HOSTED:
            # Let the runner process only the checked success commands. A
            # deliberately broken archive must not mark a healthy job red.
            sys.stdout.buffer.write(log.encode())
            sys.stdout.buffer.flush()

    def test_bad_python(self):
        corrupt = self.home / "broken.zip"
        corrupt.write_bytes(b"x" * self.python.stat().st_size)
        log = self.install(python=corrupt, ok=False)
        self.groups(log, error=True)
        self.assertIn("::error title=Installation failed (verify)::", log)
        self.assertIn("Component python failed.", log.splitlines()[-1])
        self.assertIn("Archive SHA-256 verification failed", log)
        self.assertFalse(self.dest.exists())
        summary = self.summary.read_text()
        self.assertIn("| verify | `python` |", summary)
        self.assertIn("1 of 2 verified", summary)
        self.assertIn("Installation failed", summary)
        self.assertNotIn("✅", summary)

    def test_opt_in_and_wrapper(self):
        plain = self.install(actions=False)
        self.assertIn("Installed Product_Kit 2.1", plain)
        self.assertNotIn("::group::", plain)
        self.assertEqual(self.summary.read_text(), "Wrapper output")
        self.dest = self.home / "other"
        log = self.install("--no-summary", signed=False)
        self.groups(log)
        self.assertIn("Installer signature — Unsigned", log)
        self.assertNotIn("OpenPGP verified", log)
        self.assertEqual(self.summary.read_text(), "Wrapper output")

    def test_setup_failure(self):
        for flag in ("--plan", "--interactive", "--unknown=%0A::notice::PRIVATE"):
            log = self.install(flag, "--no-summary", ok=False)
            self.assertEqual(len(log.splitlines()), 1)
            self.assertTrue(log.startswith("::error title=Installation failed (setup)::"))
            self.assertEqual(self.summary.read_text(), "Wrapper output")
        self.install("--invalid", ok=False)
        self.assertIn("Archive SHA-256 — Not checked", self.summary.read_text())

    @unittest.skipIf((OS, ARCH) == ("macos", "amd64"), "The example has no Intel Mac build")
    def test_signed_provenance(self):
        # A file destination stops the install after authenticating the real
        # Elide proof and before opening or allocating an archive.
        cmd = [] if os.name == "nt" else ["sh"]
        cmd.extend([self.attested, "--github-actions", "--no-path", "--prefix", self.base,
                    "--no-telemetry", "--require-attestation", "--archive", self.base])
        p = subprocess.run(cmd, env=dict(os.environ, GITHUB_STEP_SUMMARY=str(self.summary)),
                           capture_output=True, timeout=30)
        self.assertNotEqual(p.returncode, 0)
        for text in (p.stdout.decode(), self.summary.read_text()):
            self.assertIn("OpenPGP verified", text)
            self.assertIn("GitHub attestation verified", text)
            self.assertIn("0 of 1 verified", text)


if __name__ == "__main__":
    if HOSTED:
        sys.argv.remove("--hosted")
    unittest.main(verbosity=0 if HOSTED else 1)
