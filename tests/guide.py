"""Release policy, inspection, and terminal interaction using isolated homes."""
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import OS, ARCH, BUILDER, run
from ui import terminal

QUESTIONS = """interactive on
question method Pick an installer
question path Update user PATH?
question cleanup Archive previous?
question confirm Commit this installation?
"""


class Guide(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / "local.zip"
        with zipfile.ZipFile(self.archive, "w") as z:
            z.writestr("bin/tool", "abc")
            z.writestr("LICENSE", "hello")
        data = self.archive.read_bytes()
        self.asset = (f"{OS} {ARCH} base default zip {len(data)} "
                      f"{hashlib.sha256(data).hexdigest()} https://example.invalid/local.zip\n")
        self.dest = self.root / ".Elide-2-default"
        self.env = dict(HOME=str(self.root), SHELL="/bin/sh", PATH="/usr/bin:/bin")
        self.exe = self.root / "install.exe"
        self.local = ["--archive", self.archive]

    def build(self, questions=QUESTIONS, version="2", inventory="2 8 bin,LICENSE", ok=True):
        self.exe.unlink(missing_ok=True)
        desc = self.root / "release"
        desc.write_text(f"Elide {version} 39\n{questions}{self.asset}contents {inventory}\n")
        run(BUILDER, desc, self.exe, ok=ok)
        self.assertEqual(self.exe.exists(), ok)

    def guided(self, answers=b"", *, extra=(), env=None, **kwargs):
        return terminal(self.exe, ["--interactive", *self.local, *extra],
                        self.env | (env or {}), answers=answers, **kwargs)

    def test_policy(self):
        self.build("")
        self.assertNotIn("--interactive", run(self.exe, "--help"))
        self.assertIn(b"built without", self.guided(ok=False))
        self.build("question path Add bin?\n")
        self.assertIn(b"built without", self.guided(ok=False))
        for bad in ("interactive on\n", "interactive on\nquestion path X\n",
                    QUESTIONS * 2, QUESTIONS + "question confirm X\n",
                    QUESTIONS + "question exec X\n", QUESTIONS.replace("Pick", "\033[2JPick")):
            self.build(bad, ok=False)

    def test_no_automatic_questions(self):
        self.build()
        out = terminal(self.exe, self.local, self.env)
        self.assertNotIn(b"Pick an installer", out)
        self.assertEqual(sorted(p.name for p in self.dest.iterdir()), ["LICENSE", "bin"])
        self.assertFalse((self.root / ".profile").exists())

    def test_terminal_gate(self):
        self.build()
        for case in (dict(env=dict(CI="true")), dict(env=dict(CODEX_THREAD_ID="42")),
                     dict(env=dict(NO_COLOR="1")), dict(env=dict(RHUN_MOTION="off")), dict(env=dict(TERM="dumb")),
                     dict(redirect=0), dict(redirect=1), dict(redirect=2),
                     dict(size=(4, 20)), dict(extra=["--plain"])):
            with self.subTest(case=case):
                out = self.guided(ok=False, **case)
                self.assertNotIn(b"Pick an installer", out)
                self.assertIn(b"human terminal", out)
                self.assertNotIn(b"\033", out)
                self.assertFalse(self.dest.exists())
        self.assertIn("human terminal", run(self.exe, "--interactive", *self.local, ok=False))

    def test_cancel_and_confirm(self):
        self.build()
        for answers in (b"q\n", b"\ny\n\n", b"\n\nq\n", b"\n\n\x04",
                        b"\n\nyes\x00ignore\n", b"\n\nyes" + b" " * 32 + b"\n"):
            out = self.guided(answers)
            self.assertNotIn(b"Reading", out)
            self.assertFalse(self.dest.exists())
            self.assertFalse((self.root / ".profile").exists())
        out = self.guided(b"\ny\nyes\n")
        self.assertLess(out.index(b"Review installation"), out.index(b"Commit this installation?"))
        self.assertIn(b"Append", out)
        self.assertIn(b"MiB expanded", out)
        self.assertIn(b"SHA-256", out)
        self.assertNotIn(b"Commit this installation?", self.guided(b"\n", ok=False))
        self.assertIn(str(self.dest), (self.root / ".profile").read_text())
        self.assertEqual((self.dest / "bin/tool").read_bytes(), b"abc")

    def test_default_path_can_be_declined(self):
        self.build(QUESTIONS + "path on\n")
        out = self.guided(b"\nn\nyes\n")
        self.assertIn(b"[Y/n]", out)
        self.assertIn(b"No PATH or registry changes", out)
        self.assertFalse((self.root / ".profile").exists())
        self.dest.rename(self.root / "declined")
        out = self.guided(b"\n\nyes\n")
        self.assertIn(str(self.dest / "bin"), (self.root / ".profile").read_text())
        self.dest.rename(self.root / "accepted")
        self.assertNotIn(b"[Y/n]", self.guided(b"\nyes\n", extra=["--no-path"]))
        self.assertNotIn(b"Update user PATH?", self.guided(b"\nyes\n", extra=["--add-path", "--prefix", self.root / "x"]))

    def test_existing_destination(self):
        self.build()
        self.dest.mkdir()
        (self.dest / "keep").write_text("mine")
        out = self.guided(b"\n", ok=False)
        self.assertIn(f"destination must be new: {self.dest} already exists".encode(), out)
        self.assertNotIn(b"Commit this installation?", out)
        self.assertEqual([p.name for p in self.dest.iterdir()], ["keep"])
        self.assertFalse((self.root / ".profile").exists())

    def test_cleanup(self):
        self.build(version="1")
        self.guided(b"\n\ny\n")
        old = self.root / ".Elide-1-default"
        unmanaged = self.root / ".Elide-unknown"
        unmanaged.mkdir()
        link = self.root / ".Elide-link"
        link.symlink_to(old)
        self.build()
        self.assertIn(b"Archive previous?", self.guided(b"\n\n1\nn\n"))
        self.assertTrue(old.is_dir())
        good = self.archive.read_bytes()
        self.archive.write_bytes(b"x" * len(good))
        self.guided(b"\n\n1\ny\n", ok=False)
        self.assertTrue(old.is_dir())
        self.archive.write_bytes(good)
        self.guided(b"\n\n1\ny\n")
        self.assertTrue(unmanaged.is_dir())
        self.assertTrue(link.is_symlink())
        self.assertFalse(old.exists())
        backups = list(self.root.glob(".Elide-backup-*/.Elide-1-default/bin/tool"))
        self.assertEqual(len(backups), 1)
        self.assertEqual(backups[0].read_text(), "abc")

    def test_cleanup_requires_private_receipt(self):
        self.build()
        old = self.root / ".Elide-1-default"
        old.mkdir()
        receipt, marker = self.root / "receipt", old / ".install-receipt"
        receipt.write_text(f"Receipt 1\nElide\n{old.name}\n")
        for link in (marker.symlink_to, marker.hardlink_to):
            with self.subTest(link=link.__name__):
                link(receipt)
                out = self.guided(b"\n\nn\n")
                self.assertNotIn(b"Archive previous?", out)
                self.assertIn(b"Leaving unmanaged directory", out)
                self.assertTrue(old.is_dir())
                marker.unlink()

    def test_manager(self):
        self.build()
        tool = self.root / "mise"
        tool.write_text(f"#!/bin/sh\ntouch '{self.root}/manager-executed'\n")
        tool.chmod(0o755)
        (self.root / "elide").symlink_to(tool)
        env = self.env | dict(PATH=f"{self.root}:/usr/bin:/bin")
        out = terminal(self.exe, ["--interactive"], env, answers=b"2\n")
        self.assertIn(b"Already on PATH", out)
        self.assertIn(b"mise use -g github:elide-dev/elide@2", out)
        self.assertFalse((self.root / "manager-executed").exists())
        if OS == "linux":
            (self.root / "apt-get").symlink_to(tool)
            out = terminal(self.exe, ["--interactive"], env, answers=b"3\n")
            self.assertIn(b"apt-get install elide", out)
            self.assertFalse((self.root / "manager-executed").exists())
        self.assertFalse(self.dest.exists())

    def test_help(self):
        self.build()
        color = terminal(self.exe, ["-h"], self.env | dict(COLORTERM="truecolor"))
        self.assertIn(b"38;2;", color)
        self.assertIn(b"--default", color)
        for args, env in ((["--help", "--plain"], {}), (["--help"], dict(CI="1"))):
            out = terminal(self.exe, args, self.env | env)
            self.assertTrue(out.isascii())
            self.assertNotIn(b"\033", out)
            self.assertIn(b"--require-attestation", out)

    def test_inspect(self):
        self.build()
        prefix = self.root / 'a"b'
        def output(*args):
            return subprocess.check_output(["sh", self.exe, *args],
                                           env=self.env | dict(TMPDIR=str(self.root)), stderr=subprocess.PIPE)
        result = json.loads(output("--dry-run", "--json", "--prefix", prefix,
                                   "--proxy", "http://secret.example"))
        self.assertEqual(result["destination"], str(prefix))
        self.assertNotIn("secret.example", str(result))
        self.assertEqual(result["inventory"], dict(entries=2, expanded_bytes=8, roots=["bin", "LICENSE"]))
        # A quoted, non-ASCII local path can span multiple JSON output buffers.
        archive = 'archive"\\' + "é" * 2048
        result = json.loads(output("--plan", "--json", "--archive", archive))
        self.assertEqual(result["archive"], archive)
        self.assertEqual(result["transport"], "Offline archive")
        self.assertIn(b"--default", output("--list"))
        self.assertEqual(output("--list-files", *self.local), b"file\t3\tbin/tool\nfile\t5\tLICENSE\n")
        self.assertEqual(output("--verify-only", *self.local), b"")
        self.assertFalse(list(self.root.glob("install-*")))
        self.assertFalse(prefix.exists())
        for args in (["--interactive", "--plan"], ["--json"], ["--prefix", "--plan"],
                     ["--plan", "--list-files"], ["--require-attestation", "--plan"]):
            run(self.exe, *args, *self.local, ok=False)
        for inventory in ("3 8 bin,LICENSE", "2 9 bin,LICENSE", "2 8 bin", "2 8 foo,bin,LICENSE"):
            self.build(inventory=inventory)
            for args in (["--verify-only"], ["--list-files"], ["--prefix", self.dest]):
                self.assertIn("invalid archive", run(self.exe, *args, *self.local, ok=False))
        self.assertFalse(self.dest.exists())


if __name__ == "__main__":
    unittest.main()
