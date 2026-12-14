"""Install over a previous installation using an owned-file manifest, offline."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import OS, ARCH, BUILDER, run
from ui import terminal

MANIFEST = ".elide-manifest"


class Base(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dest = self.root / "app"
        self.outside = self.root / "outside"
        self.outside.mkdir()
        (self.outside / "precious").write_text("keep")

    def release(self, tag, files, directives=f"upgrade {MANIFEST}\n", version="1"):
        archive = self.root / f"{tag}.zip"
        with zipfile.ZipFile(archive, "w") as z:
            for name in files:
                z.writestr(name, f"{tag}:{name}")
        data = archive.read_bytes()
        desc = self.root / f"{tag}.rhun"
        desc.write_text(f"Example {version} 39\n{directives}{OS} {ARCH} base default zip {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} https://example.invalid/{tag}.zip\n")
        exe = self.root / f"{tag}.exe"
        exe.unlink(missing_ok=True)
        run(BUILDER, desc, exe)
        return exe, archive

    def install(self, release, *args, ok=True):
        exe, archive = release
        p = subprocess.run(["sh", exe, "--archive", archive, "--prefix", self.dest, *args],
                           capture_output=True, text=True, env=dict(os.environ, TMPDIR=str(self.root)))
        self.assertEqual(p.returncode == 0, ok, p.stdout + p.stderr)
        self.assertFalse(list(self.root.glob("app.install-*")), p.stderr)
        return p.stdout + p.stderr

    def plan(self, release):
        exe, _ = release
        return json.loads(subprocess.check_output(["sh", exe, "--plan", "--json", "--prefix", self.dest],
                                                  stderr=subprocess.DEVNULL))

    def tree(self):
        return sorted(str(p.relative_to(self.dest)) + ("/" if p.is_dir() and not p.is_symlink() else "")
                      for p in self.dest.rglob("*"))


@unittest.skipIf(os.name == "nt", "Unix trees only")
class Upgrade(Base):
    def test_upgrade_keeps_user_files_and_prunes_owned(self):
        v1 = self.release("v1", ["bin/tool", "lib/old.so", "lib/keep.so", "README"])
        v2 = self.release("v2", ["bin/tool", "lib/keep.so", "lib/new/a.so", "README"], version="2")
        plan = self.plan(v1)
        self.assertEqual((plan["replaces"], plan["manifest"], plan["owned_files"]), (False, MANIFEST, None))
        self.install(v1)
        self.assertEqual((self.dest / MANIFEST).read_text(), "README\nbin/tool\nlib/keep.so\nlib/old.so\n")
        (self.dest / "lib/user.txt").write_text("mine")
        (self.dest / "plugins/empty").mkdir(parents=True)
        (self.dest / "plugins/conf").write_text("cfg")
        (self.dest / "lib/outside-link").symlink_to(self.outside)
        plan = self.plan(v2)
        self.assertEqual((plan["replaces"], plan["owned_files"]), (True, 4))
        self.assertIn("Only the 4 files listed in .elide-manifest",
                      run(v2[0], "--plan", "--prefix", self.dest))
        out = self.install(v2)
        self.assertIn("Kept 3 files it did not own and removed 1 it no longer ships", out)
        self.assertEqual(self.tree(), sorted([
            MANIFEST, "README", "bin/", "bin/tool", "lib/", "lib/keep.so", "lib/new/", "lib/new/a.so",
            "lib/outside-link", "lib/user.txt", "plugins/", "plugins/conf", "plugins/empty/"]))
        self.assertEqual((self.dest / "bin/tool").read_text(), "v2:bin/tool")
        self.assertEqual((self.dest / "lib/user.txt").read_text(), "mine")
        self.assertTrue((self.dest / "lib/outside-link").is_symlink())
        self.assertEqual((self.dest / MANIFEST).read_text(), "README\nbin/tool\nlib/keep.so\nlib/new/a.so\n")
        self.assertEqual((self.outside / "precious").read_text(), "keep")
        # Reinstalling the same release is an upgrade with nothing to remove.
        self.assertIn("removed 0", self.install(v2))
        self.assertEqual((self.dest / "lib/user.txt").read_text(), "mine")

    def test_owned_symlinks_are_removed_not_followed(self):
        v1 = self.release("v1", ["bin/tool", "lib/a"])
        self.install(v1)
        (self.dest / "lib/a").unlink()
        (self.dest / "lib/a").symlink_to(self.outside / "precious")
        (self.dest / "share").symlink_to(self.outside)
        manifest = self.dest / MANIFEST
        manifest.write_text(manifest.read_text() + "share/precious\nshare\n")
        self.install(self.release("v2", ["bin/tool"], version="2"))
        self.assertEqual(self.tree(), [MANIFEST, "bin/", "bin/tool"])
        self.assertEqual(sorted(p.name for p in self.outside.iterdir()), ["precious"])
        self.assertEqual((self.outside / "precious").read_text(), "keep")

    def test_refusals_leave_destination_unchanged(self):
        v1 = self.release("v1", ["bin/tool"])
        self.dest.mkdir()
        (self.dest / "notes").write_text("mine")
        self.assertIn("not empty and has no owned-file manifest", self.install(v1, ok=False))
        self.assertEqual(self.tree(), ["notes"])
        for text in ("../escape\n", "/etc/passwd\n", f"{MANIFEST}\n", "a\0b\n"):
            with self.subTest(manifest=text):
                (self.dest / MANIFEST).write_text(text)
                self.assertIn("manifest is unsafe or invalid", self.install(v1, ok=False))
                self.assertEqual(self.tree(), sorted([MANIFEST, "notes"]))
        (self.dest / MANIFEST).unlink()
        (self.dest / MANIFEST).symlink_to(self.outside / "precious")
        self.assertIn("unsafe or invalid", self.install(v1, ok=False))
        (self.dest / MANIFEST).unlink()
        (self.dest / "notes").unlink()
        self.dest.rmdir()
        self.dest.symlink_to(self.outside)
        self.assertIn("not a directory", self.install(v1, ok=False))
        self.dest.unlink()
        self.dest.write_text("file")
        self.assertIn("not a directory", self.install(v1, ok=False))
        self.assertEqual(self.dest.read_text(), "file")
        self.assertEqual(sorted(p.name for p in self.outside.iterdir()), ["precious"])

    def test_conflicting_user_file_is_refused(self):
        self.install(self.release("v1", ["bin/tool"]))
        (self.dest / "bin/extra").write_text("mine")
        out = self.install(self.release("v2", ["bin/tool", "bin/extra"], version="2"), ok=False)
        self.assertIn("previous manifest does not list it", out)
        self.assertEqual((self.dest / "bin/tool").read_text(), "v1:bin/tool")
        self.assertEqual((self.dest / "bin/extra").read_text(), "mine")

    def test_empty_directory_and_foreign_manifest_format(self):
        self.dest.mkdir()
        v1 = self.release("v1", ["bin/tool", "lib/x"])
        self.assertTrue(self.plan(v1)["replaces"])
        self.install(v1)
        self.assertEqual(self.tree(), [MANIFEST, "bin/", "bin/tool", "lib/", "lib/x"])
        # The format Elide's own installer writes: CRLF tolerated, duplicates ignored.
        (self.dest / MANIFEST).write_text("lib/x\r\nbin/tool\r\nbin/tool\r\n\r\n")
        self.install(self.release("v2", ["bin/tool"], version="2"))
        self.assertEqual(self.tree(), [MANIFEST, "bin/", "bin/tool"])

    def test_archive_cannot_ship_the_manifest(self):
        self.install(self.release("v1", ["bin/tool", MANIFEST]), ok=False)
        self.assertFalse(self.dest.exists())

    def test_default_manifest_and_opt_in(self):
        plain = self.release("plain", ["bin/tool"], directives="")
        self.install(plain)
        self.assertFalse((self.dest / ".install-manifest").exists())
        self.assertIn("destination must be new", self.install(plain, ok=False))
        self.assertIsNone(self.plan(plain)["manifest"])
        default = self.release("default", ["bin/tool"], directives="upgrade\n")
        self.assertIn("no owned-file manifest", self.install(default, ok=False))
        self.dest = self.root / "fresh"
        self.install(default)
        self.assertEqual((self.dest / ".install-manifest").read_text(), "bin/tool\n")


@unittest.skipUnless(shutil.which("strace") and OS == "linux", "fault injection needs strace on Linux")
class Faults(Base):
    """Force the two-rename fallback and failures at each step with strace."""

    def faulty(self, release, *injections, ok=True):
        exe, archive = release
        injects = [arg for spec in ("renameat2:error=ENOSYS", *injections) for arg in ("-e", f"inject={spec}")]
        p = subprocess.run(["strace", "-f", "-qq", "-o", os.devnull, "-e", "trace=renameat2,renameat", *injects,
                            "sh", exe, "--archive", archive, "--prefix", self.dest],
                           capture_output=True, text=True, env=dict(os.environ, TMPDIR=str(self.root)))
        self.assertEqual(p.returncode == 0, ok, p.stdout + p.stderr)
        return p.stderr

    def snapshot(self):
        return {p: (self.dest / p).read_bytes() for p in self.tree() if not p.endswith("/")}

    def test_fallback_and_rollback(self):
        self.install(self.release("v1", ["bin/tool", "lib/old"]))
        (self.dest / "a").write_text("mine")
        (self.dest / "bin/b").write_text("mine")
        v2 = self.release("v2", ["bin/tool"], version="2")
        before = self.snapshot()
        # Second carry fails, then the switch itself fails after the first rename.
        for fault in ("renameat:error=EXDEV:when=2", "renameat:error=EACCES:when=4"):
            with self.subTest(fault=fault):
                self.assertIn("It was left in place", self.faulty(v2, fault, ok=False))
                self.assertEqual(self.snapshot(), before)
                self.assertFalse(list(self.root.glob("app.install-*")))
        self.faulty(v2)
        self.assertEqual(self.tree(), sorted([MANIFEST, "a", "bin/", "bin/b", "bin/tool"]))
        self.assertFalse(list(self.root.glob("app.install-*")))


@unittest.skipIf(os.name == "nt", "Unix terminals only")
class GuidedUpgrade(unittest.TestCase):
    def test_review_and_install_over_previous(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "a.zip"
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("bin/tool", "abc")
            data = archive.read_bytes()
            desc = root / "release"
            desc.write_text(f"Example 1 39\ninteractive on\nupgrade\nquestion confirm Install now?\n"
                            f"{OS} {ARCH} base default zip {len(data)} {hashlib.sha256(data).hexdigest()} "
                            "https://example.invalid/a.zip\n")
            exe = root / "i.exe"
            run(BUILDER, desc, exe)
            dest = root / "dest"
            env = dict(HOME=str(root), SHELL="/bin/sh", PATH="/usr/bin:/bin", TMPDIR=str(root))
            args = ["--interactive", "--archive", archive, "--prefix", dest]
            terminal(exe, args, env, answers=b"y\n")
            (dest / "user").write_text("mine")
            out = terminal(exe, args, env, answers=b"y\n")
            self.assertIn(b"Replaces the previous installation", out)
            self.assertEqual((dest / "user").read_text(), "mine")
            self.assertEqual((dest / ".install-manifest").read_text(), "bin/tool\n")


if __name__ == "__main__":
    unittest.main()
