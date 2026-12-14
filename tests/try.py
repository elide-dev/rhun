"""Run the Docker trial against a tiny offline application on the Docker host."""
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

PROBE = b'''#!/usr/bin/env python3
import json, os, pathlib, socket, sys, time

assert os.getuid() == os.getgid() == 65532
status = dict(row.split(":", 1) for row in open("/proc/self/status") if ":" in row)
assert status["NoNewPrivs"].strip() == "1"
assert int(status["CapEff"], 16) == 0 and int(status["CapBnd"], 16) == 0
assert os.environ["DO_NOT_TRACK"] == "1"
assert os.environ["PATH"].split(":")[0] == "/opt/app/bin"
assert os.environ["HOME"] == os.getcwd() == "/tmp"
assert not os.getenv("HTTPS_PROXY") and not os.getenv("https_proxy")
assert not pathlib.Path("/var/run/docker.sock").exists()
# Docker Desktop can also expose disconnected tunnel devices.
up = {name for _, name in socket.if_nameindex()
      if int(pathlib.Path("/sys/class/net", name, "flags").read_text(), 16) & 1}
assert up == {"lo"}, up
assert len(open("/proc/net/route").read().splitlines()) == 1
assert os.statvfs("/").f_flag & os.ST_RDONLY
assert os.statvfs("/opt/app").f_flag & os.ST_RDONLY
assert os.listdir("/opt/app") == ["bin"]
scratch = pathlib.Path("private-scratch")
assert not scratch.exists() and not pathlib.Path("/tmp/input").exists()
scratch.write_text("ok")
print(json.dumps(sys.argv[1:]), flush=True)
if "--wait" in sys.argv:
    time.sleep(90)
if "--fail" in sys.argv:
    sys.exit(23)
'''


def volumes():
    return set(subprocess.check_output(["docker", "volume", "ls", "-q", "--filter",
                                        "name=^trial-"], text=True).splitlines())


class Trial(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        workspace = TemporaryDirectory()
        cls.addClassCleanup(workspace.cleanup)
        root = Path(workspace.name)
        cls.archive = root / "ZIP, with spaces.zip"
        installer = root / "setup file.exe"
        with zipfile.ZipFile(cls.archive, "w") as bundle:
            entry = zipfile.ZipInfo("bin/probe")
            entry.external_attr = 0o100755 << 16
            bundle.writestr(entry, PROBE)
        payload = cls.archive.read_bytes()
        descriptor = root / "release.rhun"
        descriptor.write_text("Trial 1.0 39\nlauncher probe\n" + "".join(
            f"linux {arch} base default zip {len(payload)} "
            f"{hashlib.sha256(payload).hexdigest()} https://example.invalid/test.zip\n"
            for arch in ("amd64", "arm64")))
        subprocess.run(["sh", "build/rhun.exe", descriptor, installer], check=True)
        cls.command = [sys.executable, "scripts/try.py", installer, "--archive", cls.archive]

    def setUp(self):
        before = volumes()
        self.addCleanup(lambda: self.assertFalse(volumes() - before))

    def invoke(self, *args):
        return subprocess.run([*self.command, *args], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=45)

    def test_isolation_and_command_status(self):
        args = ["--fail", "a b", "$(echo literal)", "--", ">>>"]
        result = self.invoke("--", "probe", *args)
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertEqual(json.loads(result.stdout), args)

    def test_refuse_unsigned_before_trial(self):
        result = self.invoke("--require-attestation", "--", "probe")
        self.assertIn("--require-attestation", result.stderr)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")

    def test_shell_requires_terminal(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 2)
        self.assertIn("COMMAND", result.stderr)

    def test_interactive_shell(self):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        with subprocess.Popen(self.command, stdin=slave, stdout=slave, stderr=subprocess.PIPE) as p:
            try:
                os.write(master, b"exit 17\n")
                _, err = p.communicate(timeout=45)
                self.assertEqual(p.returncode, 17, err)
            finally:
                if p.poll() is None:
                    p.terminate()

    def test_interrupt_trial(self):
        with subprocess.Popen([*self.command, "--", "probe", "--wait"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                self.assertTrue(select.select([p.stdout], [], [], 45)[0])
                self.assertEqual(p.stdout.readline(), b'["--wait"]\n')
            finally:
                if p.poll() is None:
                    p.terminate()
                _, err = p.communicate(timeout=20)
            self.assertEqual(p.returncode, 143, err)


if __name__ == "__main__":
    unittest.main()
