"""Descriptor-controlled default destinations with isolated homes and environments."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import OS, ARCH, BUILDER, run


@unittest.skipIf(os.name == "nt", "Unix homes only")
class Destination(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.zip = self.root / "payload.zip"
        with zipfile.ZipFile(self.zip, "w") as z:
            z.writestr("bin/example", "tool")
        data = self.zip.read_bytes()
        self.row = (f"{OS} {ARCH} base small zip {len(data)} "
                    f"{hashlib.sha256(data).hexdigest()} https://example.org/a.zip\n")
        self.exe = self.root / "setup.exe"

    def build(self, directives="", ok=True):
        self.exe.unlink(missing_ok=True)
        desc = self.root / "release"
        desc.write_text("Example 2.1 88\n" + directives + self.row)
        run(BUILDER, desc, self.exe, ok=ok)

    def stage(self, *args, ok=True, **env):
        environment = dict(PATH=os.environ["PATH"], HOME=str(self.home), TMPDIR=str(self.root), **env)
        p = subprocess.run(["sh", self.exe, "--small", *args], capture_output=True, text=True, env=environment)
        self.assertEqual(p.returncode == 0, ok, p.stdout + p.stderr)
        return p

    def plan(self, *args, **env):
        return json.loads(self.stage("--plan", "--json", *args, **env).stdout)

    def test_existing_descriptors_keep_versioned_home(self):
        self.build()
        plan = self.plan()
        self.assertEqual(plan["destination"], str(self.home / ".Example-2.1-small"))
        self.assertEqual(plan["destination_source"], "default")
        self.assertFalse(plan["create_parents"])
        self.assertEqual(self.plan(EXAMPLE_HOME="/elsewhere")["destination"], str(self.home / ".Example-2.1-small"))
        self.assertNotIn("=DIR", run(self.exe, "--help"))

    def test_data_home_and_override(self):
        self.build("destination data example EXAMPLE_HOME\n")
        dest = self.home / ".local/share/example"
        plan = self.plan()
        self.assertEqual((plan["destination"], plan["destination_source"], plan["create_parents"]),
                         (str(dest), "release", True))
        self.assertIn(f"Destination: {dest} (release default) | creates missing parents",
                      self.stage("--plan").stdout)
        self.assertFalse((self.home / ".local").exists())
        self.stage("--archive", self.zip)
        self.assertEqual((dest / "bin/example").read_text(), "tool")
        for parent in (self.home / ".local", self.home / ".local/share"):
            self.assertEqual(parent.stat().st_mode & 0o777, 0o700)
        self.assertFalse(self.plan()["create_parents"])
        self.assertIn(f"destination must be new: {dest}", self.stage("--archive", self.zip, ok=False).stderr)

        xdg = self.root / "xdg"
        self.assertEqual(self.plan(XDG_DATA_HOME=str(xdg))["destination"], str(xdg / "example"))
        self.assertEqual(self.plan(XDG_DATA_HOME="relative/share")["destination"], str(dest))

        override = self.root / "custom"
        plan = self.plan(EXAMPLE_HOME=str(override), XDG_DATA_HOME=str(xdg))
        self.assertEqual((plan["destination"], plan["destination_source"], plan["create_parents"]),
                         (str(override), "EXAMPLE_HOME", False))
        self.assertIn("(from EXAMPLE_HOME)", self.stage("--plan", EXAMPLE_HOME=str(override)).stdout)
        self.stage("--archive", self.zip, EXAMPLE_HOME=str(override))
        self.assertTrue((override / "bin/example").is_file())
        # The override is a user choice like --prefix: its parent must already exist.
        self.stage("--archive", self.zip, ok=False, EXAMPLE_HOME=str(self.root / "missing/dir"))
        self.assertFalse((self.root / "missing").exists())
        self.assertIn("EXAMPLE_HOME must be an absolute path",
                      self.stage("--plan", ok=False, EXAMPLE_HOME="relative").stderr)
        prefix = self.root / "prefix"
        plan = self.plan("--prefix", prefix, EXAMPLE_HOME=str(override))
        self.assertEqual((plan["destination"], plan["destination_source"]), (str(prefix), "prefix"))
        self.assertIn("EXAMPLE_HOME=DIR", run(self.exe, "--help"))

    def test_fixed_home_directory(self):
        self.build("destination home .example\n")
        plan = self.plan(XDG_DATA_HOME=str(self.root))
        self.assertEqual((plan["destination"], plan["create_parents"]), (str(self.home / ".example"), False))
        self.assertEqual(self.plan(EXAMPLE_HOME="/ignored")["destination"], str(self.home / ".example"))
        self.stage("--archive", self.zip)
        self.assertTrue((self.home / ".example/bin/example").is_file())
        env = dict(PATH=os.environ["PATH"], TMPDIR=str(self.root))
        p = subprocess.run(["sh", self.exe, "--small", "--plan"], capture_output=True, text=True, env=env)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("specify --prefix", p.stderr)

    def test_invalid_directives(self):
        for bad in ("destination data ../x\n", "destination data x lower\n", "destination usr x\n",
                    "destination data x\ndestination data y\n"):
            self.build(bad, ok=False)
        desc = self.root / "release"
        desc.write_text("Example 2.1 88\n" + self.row + "destination data x\n")
        run(BUILDER, desc, self.exe, ok=False)


if __name__ == "__main__":
    unittest.main()
