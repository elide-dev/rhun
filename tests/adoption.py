"""Use the compatibility flags and descriptor defaults in isolated homes."""
import hashlib
import json
from pathlib import Path
import os
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import ARCH, BUILDER, OS, run


class Adoption(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.env = dict(HOME=tmp.name, PATH=os.environ["PATH"], SHELL="/bin/sh")
        self.exe = self.home / "installer.exe"
        self.base = self.home / "base.zip"
        self.extra = self.home / "python.zip"
        desc = self.home / "release"
        lines = ["Product 2 39", "destination xdg product PRODUCT_HOME", "manifest .owned"]
        for name, path in (("", self.base), ("component python ", self.extra)):
            with zipfile.ZipFile(path, "w") as z:
                z.writestr(path.stem, "example")
            data = path.read_bytes()
            sha = hashlib.sha256(data).hexdigest()
            lines.append(f"{name}{OS} {ARCH} base default zip {len(data)} {sha} "
                         f"https://example.invalid/{path.name}")
        desc.write_text("\n".join(lines))
        run(BUILDER, desc, self.exe)

    def command(self, *args, ok=True):
        p = subprocess.run(["sh", self.exe, *args], capture_output=True, text=True,
                           cwd=self.home, env=self.env, timeout=10)
        self.assertEqual(not p.returncode, ok, p.stderr)
        return p

    def plan(self, *args):
        return json.loads(self.command("--plan", "--json", *args).stdout)

    def test_locations(self):
        default = self.home / ".local/share/product"
        self.assertEqual(self.plan()["destination"], str(default))
        self.env["XDG_DATA_HOME"] = "relative"
        self.assertEqual(self.plan()["destination"], str(default))
        self.env["XDG_DATA_HOME"] = str(self.home / "data")
        self.assertEqual(self.plan()["destination"], str(self.home / "data/product"))
        self.env["PRODUCT_HOME"] = str(self.home / "custom")
        self.assertEqual(self.plan()["destination"], str(self.home / "custom"))
        self.assertEqual(self.plan("--install-dir=other/")["destination"], "other")
        self.assertEqual(self.plan("--prefix", "explicit")["destination"], "explicit")
        self.assertFalse((self.home / ".local").exists())
        self.assertFalse((self.home / "data").exists())
        self.assertFalse((self.home / "custom").exists())
        self.env.clear()
        self.env.update(HOME=str(self.home), PATH=os.environ["PATH"])
        result = self.command("--archive", self.base, "--yes", "--no-banner", "--trace")
        self.assertIn("Installed Product 2", result.stdout)
        self.assertIn("Archive 1 of 1", result.stderr)
        self.assertNotIn("Unsigned development installer", result.stderr)
        self.assertEqual((default / "base").read_text(), "example")

    def test_compatibility(self):
        sha = hashlib.sha256(self.base.read_bytes()).hexdigest()
        args = ["--archive", self.base, "--installer-format=zip", f"--install-digest={sha}"]
        for flag in ("--noninteractive", "--yes", "-y"):
            result = self.command(flag, "--no-color", "--debug", *args)
            self.assertIn("Selected", result.stderr)
            self.assertNotIn("\033", result.stdout + result.stderr)
            self.command(flag, "--interactive", *args, ok=False)
        for conflict in (["--no-path", "--add-path"], ["--install-dir=x", "--prefix", "y"],
                         ["--install-digest=oops"], ["--install-digest", "a" * 64],
                         ["--installer-format=txz"], ["--libc=other"], ["--yes=1"]):
            self.command("--plan", *conflict, ok=False)

    def test_requirements(self):
        desc = self.home / "release"
        header, base, overlay = desc.read_text().rsplit("\n", 2)
        rows = [base, overlay] + [overlay.replace("component python ", f"component {name} ")
                                 for name in ("jdk", "jvm", "tools")]
        rules = ["requires jvm jdk", "requires python jdk", "requires tools jvm python",
                 "requires all tools"]

        def build(directives, distributions, ok=True):
            self.exe.unlink(missing_ok=True)
            desc.write_text("\n".join([header, *directives, *distributions]))
            run(BUILDER, desc, self.exe, ok=ok)

        build(rules, rows)
        self.assertIn("--with-all", self.command("--help").stdout)
        parts = self.plan("--with-all", "--with-python")["components"]
        self.assertEqual([p["name"] for p in parts], ["jdk", "jvm", "python", "tools"])
        self.assertEqual([p["requested"] for p in parts], [False, False, True, False])
        self.command("--plan", "--only-base", "--with-all", ok=False)
        build(["requires jvm missing"], rows, False)
        build([*rules, "requires jdk tools"], rows, False)
        build(rules, [*rows, base.replace("default", "small"),
                      overlay.replace("default", "small")], False)

    def test_components(self):
        self.assertEqual(self.plan()["components"], [])
        online = self.plan("--with-python")
        self.assertEqual(online["manifest"], ".owned")
        self.assertEqual(online["components"][0]["name"], "python")
        self.assertIsNone(online["components"][0]["archive"])
        args = ["--archive", self.base, f"--with-python={self.extra}"]
        local = self.plan(*args)
        self.assertEqual(local["components"][0]["archive"], str(self.extra))
        self.assertEqual(local["components"][0]["sha256"], hashlib.sha256(self.extra.read_bytes()).hexdigest())
        for bad in (["--with-unknown"], ["--with-python"] * 2, ["--with-python", "--archive", self.base],
                    [f"--with-python={self.extra}"]):
            self.command("--plan", *bad, ok=False)
        self.assertIn("python", self.command("--list-files", *args).stdout)
        self.command("--verify-only", *args)
        self.extra.write_bytes(b"x" * self.extra.stat().st_size)
        for mode in ([], ["--verify-only"], ["--list-files"]):
            self.assertIn("SHA-256 mismatch", self.command(*mode, *args, ok=False).stderr)
        self.assertFalse((self.home / ".local/share/product").exists())


if __name__ == "__main__":
    unittest.main()
