"""Automatic musl selection from host libc facts, offline. Set RHUN_DOCKER=1 to
also check Alpine (musl) and Debian 11 (glibc 2.31) containers."""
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


@unittest.skipUnless(OS == "linux", "libc selection applies to Linux rows")
class Libc(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.rows = {}
        for flavor in ("default", "musl"):
            archive = self.root / f"{flavor}.zip"
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("bin/tool", flavor)
            data = archive.read_bytes()
            self.rows[flavor] = (f"{OS} {ARCH} base {flavor} zip {len(data)} "
                                 f"{hashlib.sha256(data).hexdigest()} https://example.invalid/{flavor}.zip\n")

    def build(self, floor, musl="libc musl\n", name="setup"):
        desc = self.root / f"{name}.rhun"
        desc.write_text("Example 1 39\n" + self.rows["default"] + f"libc glibc {floor}\n" + self.rows["musl"] + musl)
        exe = self.root / f"{name}.exe"
        run(BUILDER, desc, exe)
        return exe

    def plan(self, exe, *args):
        return json.loads(subprocess.check_output(["sh", exe, "--plan", "--json", *args], stderr=subprocess.DEVNULL))

    def test_host_glibc_keeps_default_until_floor(self):
        current = self.build("2.17", name="current")
        plan = self.plan(current)
        self.assertEqual(plan["variant"], "default")
        libc = plan["libc"]
        self.assertEqual((libc["requires"], libc["auto_selected"]), ("glibc 2.17", False))
        if libc["host"] != "glibc":
            self.skipTest(f"host libc is {libc['host']}")
        major, minor = map(int, libc["host_version"].split("."))
        self.assertGreaterEqual((major, minor), (2, 17))
        self.assertIn(f"C library: glibc 2.17 | host glibc {libc['host_version']}", run(current, "--plan"))

        future = self.build("99.0", name="future")
        plan = self.plan(future)
        self.assertEqual((plan["variant"], plan["libc"]["requires"], plan["libc"]["auto_selected"]),
                         ("musl", "musl", True))
        self.assertIn("selected --musl automatically", run(future, "--plan"))
        # Explicit variants always win.
        plan = self.plan(future, "--default")
        self.assertEqual((plan["variant"], plan["libc"]["auto_selected"]), ("default", False))
        self.assertIn("this build may not run here", run(future, "--plan", "--default"))
        self.assertEqual(self.plan(current, "--musl")["variant"], "musl")
        out = run(future, "--archive", self.root / "musl.zip", "--prefix", self.root / "dest")
        self.assertIn("Installed Example", out)
        self.assertEqual((self.root / "dest/bin/tool").read_text(), "musl")
        self.assertIn("Automatic on musl or old glibc", run(future, "--help"))

    def test_without_a_musl_row_the_default_stays(self):
        exe = self.build("99.0", musl="")
        plan = self.plan(exe)
        self.assertEqual((plan["variant"], plan["libc"]["auto_selected"]), ("default", False))
        self.assertNotIn("Automatic", run(exe, "--help"))

    def test_existing_descriptors_skip_detection(self):
        desc = self.root / "plain.rhun"
        desc.write_text("Example 1 39\n" + self.rows["default"] + self.rows["musl"])
        exe = self.root / "plain.exe"
        run(BUILDER, desc, exe)
        plan = self.plan(exe)
        self.assertEqual((plan["variant"], plan["libc"]), ("default", None))
        self.assertNotIn("C library", run(exe, "--plan"))

    @unittest.skipUnless(os.environ.get("RHUN_DOCKER") == "1" and shutil.which("docker"), "set RHUN_DOCKER=1")
    def test_containers(self):
        exes = {floor: self.build(floor, name=floor) for floor in ("2.17", "2.31", "2.34")}
        script = "; ".join(f"sh /w/{floor}.exe --plan --json 2>/dev/null" for floor in exes)
        for image, expected in (("alpine:3.20", ["musl", "musl", "musl"]),
                                ("debian:bullseye-slim", ["default", "default", "musl"])):
            with self.subTest(image=image):
                out = subprocess.check_output(["docker", "run", "--rm", "--network", "none", "-v",
                                               f"{self.root}:/w:ro", image, "sh", "-c", script], text=True)
                plans = [json.loads(line) for line in out.splitlines()]
                self.assertEqual([p["variant"] for p in plans], expected)


if __name__ == "__main__":
    unittest.main()
