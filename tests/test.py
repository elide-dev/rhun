"""Exercise the real APE builder and stage without a network or host installation."""
import hashlib
import os
from pathlib import Path
import platform
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

OS = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
ARCH = "arm64" if platform.machine().lower() in ("arm64", "aarch64") else "amd64"
BUILDER = Path("build/rhun.exe").resolve()


def run(binary, *args, ok=True):
    cmd = ([] if os.name == "nt" else ["sh"]) + [binary, *args]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if (p.returncode == 0) != ok:
        raise AssertionError((cmd, p.returncode, p.stdout, p.stderr))
    return p.stdout + p.stderr


class Installer(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.zip = self.root / "payload.zip"
        self.exe = self.root / "setup.exe"
        self.dest = self.root / "dest"
        self.desc = self.root / "release"

    def package(self, *names, link=None):
        with zipfile.ZipFile(self.zip, "w", zipfile.ZIP_DEFLATED) as z:
            for name in names:
                z.writestr(name, name * 4096)
            if link:
                info = zipfile.ZipInfo("bin/link")
                info.external_attr = 0o120777 << 16
                z.writestr(info, link)
        data = self.zip.read_bytes()
        self.row = (f"{OS} {ARCH} base small zip {len(data)} "
                    f"{hashlib.sha256(data).hexdigest()} https://example.org/a.zip\n")
        self.desc.write_text("Example 2.1 88\n" + self.row)
        run(BUILDER, self.desc, self.exe)

    def install(self, ok=True):
        out = run(self.exe, "--small", "--prefix", self.dest, "--archive", self.zip, ok=ok)
        self.assertFalse(list(self.root.glob("dest.install-*")))
        return out

    def test_roundtrip(self):
        self.package(*(f"bin/file{i}" for i in range(200)))
        self.assertIn("Example", run(self.exe, "--plan", "--small"))
        run(self.exe, "--plan", "--unknown", ok=False)
        self.assertFalse(self.dest.exists())
        self.install()
        self.install(ok=False)
        self.assertEqual((self.dest / "bin/file99").read_text(), "bin/file99" * 4096)
        run(BUILDER, self.desc, self.exe, ok=False)

    def test_unattended_aliases(self):
        self.package("bin/tool")
        for flag in ("-y", "--yes", "--noninteractive"):
            self.assertIn("Destination:", run(self.exe, "--small", flag, "--plan", "--prefix", self.dest))
            run(self.exe, "--small", flag, "--interactive", "--archive", self.zip, "--prefix", self.dest, ok=False)
            self.assertFalse(self.dest.exists())
        run(self.exe, "--small", "-y", "--yes", "--noninteractive", "--prefix", self.dest, "--archive", self.zip)
        self.assertTrue((self.dest / "bin/tool").is_file())
        self.assertIn("--yes", run(self.exe, "--help"))
        self.desc.write_text("Example 1 1\n" + self.row.replace(" small ", " yes "))
        run(BUILDER, self.desc, self.root / "reserved.exe", ok=False)

    def test_existing_destination(self):
        self.package("bin/tool")
        cmd = ["sh", self.exe, "--small", "--archive", self.zip, "--prefix", self.dest]
        for kind in ("directory", "empty", "file", "link", "dangling"):
            with self.subTest(kind=kind):
                if kind == "directory":
                    self.dest.mkdir()
                    (self.dest / "keep").write_text("mine")
                elif kind == "empty":
                    self.dest.mkdir()
                elif kind == "file":
                    self.dest.write_text("mine")
                else:
                    target = self.root / "target"
                    if kind == "link":
                        target.mkdir()
                    self.dest.symlink_to(target)
                p = subprocess.run(cmd, capture_output=True, text=True)
                self.assertEqual(p.returncode, 1, p.stderr)
                self.assertIn(f"destination must be new: {self.dest} already exists", p.stderr)
                self.assertFalse(list(self.root.glob("dest.install-*")))
                if kind == "directory":
                    self.assertEqual([x.name for x in self.dest.iterdir()], ["keep"])
                if kind == "link":
                    self.assertEqual(list((self.root / "target").iterdir()), [])
                if self.dest.is_dir() and not self.dest.is_symlink():
                    for child in self.dest.iterdir():
                        child.unlink()
                    self.dest.rmdir()
                else:
                    self.dest.unlink()
                if (self.root / "target").is_dir():
                    (self.root / "target").rmdir()

    def test_tamper(self):
        self.package("tool")
        data = bytearray(self.zip.read_bytes())
        data[0] ^= 1
        self.zip.write_bytes(data)
        self.assertIn("SHA-256 mismatch", self.install(False))
        self.assertFalse(self.dest.exists())

    def test_paths(self):
        for path in ("../escape", "/absolute", "C:/bad", "aux.txt", "a/../b", "a\\b"):
            self.package(path)
            self.install(False)
            self.assertFalse(self.dest.exists())
            self.exe.unlink()
        self.package("bin/tool", link="../../escape")
        self.install(False)
        self.assertFalse(self.dest.exists())

    def test_codec_and_jobs(self):
        self.package("tool")
        self.exe.unlink()
        size = self.zip.stat().st_size
        stored = self.row.replace(f"zip {size} ", f"store {size * 2} ")
        self.desc.write_text("Example 1 10\n" + self.row + stored)
        run(BUILDER, self.desc, self.exe)
        args = ["--small", "--plan", "--jobs", "1", "--mbps"]
        self.assertIn("small zip", run(self.exe, *args, "10"))
        self.assertIn("small store", run(self.exe, *args, "10000"))
        run(self.exe, "--small", "--plan", "--jobs", "0", ok=False)
        run(self.exe, "--small", "--plan", "--jobs", "4x", ok=False)

    def test_descriptor(self):
        self.package("tool")
        for row in (self.row.replace("https:", "http:"), self.row * 2, "bad", self.row.replace("zip ", "sh ")):
            self.desc.write_text("Example 1 10\n" + row)
            run(BUILDER, self.desc, self.root / "invalid.exe", ok=False)


if __name__ == "__main__":
    unittest.main()
