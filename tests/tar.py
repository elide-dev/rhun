"""Offline tar cases for the APE installer and the instrumented host reader."""
import gzip
import hashlib
import json
from io import BytesIO
import lzma
import os
from pathlib import Path
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import unittest

from test import ARCH, BUILDER, OS, run

DATA = b"example" * 20000
LONG = "share/" + "a" * 120 + ".txt"


def archive(name="bin/tool", link="../bin/tool", fmt=tarfile.GNU_FORMAT, special=None):
    raw = BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=fmt) as tar:
        for directory in ("./", "./bin/"):
            info = tarfile.TarInfo(directory)
            info.type = tarfile.DIRTYPE
            info.mtime = 1.5  # A pax timestamp can also precede the root marker.
            tar.addfile(info)
        if link:
            info = tarfile.TarInfo("./share/command")
            info.type = tarfile.SYMTYPE
            info.linkname = link
            tar.addfile(info)
        for path, body in ((name, DATA), (LONG, b"text")):
            info = tarfile.TarInfo(path)
            info.mode = 0o755
            info.size = len(body)
            tar.addfile(info, BytesIO(body))
        if special:
            info = tarfile.TarInfo("unsafe")
            info.type = special
            info.linkname = "bin/tool"
            tar.addfile(info)
    return raw.getvalue()


class CompressedTar(unittest.TestCase):
    def fixture(self, fmt, data, contents="", valid=True):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        desc, exe = root / "example.rhun", root / "example.exe"
        payload, dest = root / f"test.{fmt}", root / "tree"
        payload.write_bytes(data)
        desc.write_text(
            f"Example 1 39\n{OS} {ARCH} base default {fmt} {len(data)} "
            f"{hashlib.sha256(data).hexdigest()} https://example.invalid/test.{fmt}\n"
            + (f"contents {contents}\n" if contents else ""))
        if os.environ.get("RHUN_TAR_HOST"):
            out = subprocess.run(["build/host/check", "extract", desc, dest, root / "second"],
                                 input=data, capture_output=True)
            self.assertEqual(out.returncode, int(not valid), out.stderr)
            if not valid:
                self.assertNotIn(b"Sanitizer", out.stderr)
                self.assertNotIn(b"runtime error:", out.stderr)
                self.assertIn(b"archive rejected", out.stderr)
        else:
            run(BUILDER, desc, exe)
            args = ["--archive", payload, "--prefix", dest]
            listing = run(exe, "--list-files", *args, ok=valid)
            if valid:
                self.assertIn(f"file\t{len(DATA)}\tbin/tool", listing)
                self.assertIn(f"file\t4\t{LONG}", listing)
            self.assertFalse(dest.exists())
            run(exe, *args, ok=valid)
            self.assertEqual(dest.exists(), valid)
            self.assertFalse(list(root.glob("tree.install-*")))
        self.assertFalse((root / "escape").exists())
        return dest

    @unittest.skipIf(os.environ.get("RHUN_TAR_HOST"), "requires the installer CLI")
    def test_choose_format(self):
        with TemporaryDirectory() as tmp:
            desc = Path(tmp) / "example.rhun"
            exe = Path(tmp) / "installer.exe"
            rows = [f"{OS} {ARCH} base default {fmt} {size} {'a' * 64} https://example.invalid/a.{fmt}"
                    for fmt, size in (("tgz", 95), ("txz", 70), ("zip", 100))]
            desc.write_text("Example 1 39\n" + "\n".join(rows) + "\n")
            run(BUILDER, desc, exe)
            for args, expected in (([], "txz"), (["--archive", "app.tgz"], "tgz"),
                                   (["--installer-format=zip"], "zip")):
                plan = json.loads(run(exe, "--plan", "--json", *args).splitlines()[0])
                self.assertEqual(plan["format"], expected)
            run(exe, "--plan", "--installer-format=zst", ok=False)

    def test_streams(self):
        link = None if os.name == "nt" else "../bin/tool"
        expanded = len(DATA) + 4 + len(link or "")
        for fmt, compress, tar_format in (("tgz", gzip.compress, tarfile.PAX_FORMAT),
                                           ("txz", lzma.compress, tarfile.GNU_FORMAT)):
            with self.subTest(fmt=fmt):
                data = compress(archive(link=link, fmt=tar_format))
                dest = self.fixture(fmt, data, f"{4 if link else 3} {expanded} bin,share")
                self.assertEqual((dest / "bin/tool").read_bytes(), DATA)
                self.assertEqual((dest / LONG).read_bytes(), b"text")
                if link:
                    self.assertTrue((dest / "bin/tool").stat().st_mode & 0o111)
                    self.assertTrue((dest / "share/command").is_symlink())
                    self.assertEqual((dest / "share/command").read_bytes(), DATA)
                self.fixture(fmt, data, "3 1 bin", valid=False)
                for broken in (data[:-1], data + b"extra", data[:-8] + bytes(8)):
                    self.fixture(fmt, broken, valid=False)

    def test_unsafe_entries_and_bad_headers(self):
        valid = archive(link=None)
        for raw in (archive(name="../escape", link=None), archive(name="/absolute", link=None),
                    archive(name="C:/bad", link=None), archive(name="aux.txt", link=None),
                    archive(link="../../escape"), archive(link="missing"),
                    archive(name=LONG, link=None), archive(name="share", link=None),
                    archive(special=tarfile.FIFOTYPE), archive(special=tarfile.LNKTYPE),
                    b"!" + valid[1:], valid[:1024], valid + b"bad"):
            self.fixture("tgz", gzip.compress(raw), valid=False)
        self.fixture("tgz", gzip.compress(valid))
        self.fixture("txz", gzip.compress(valid), valid=False)


if __name__ == "__main__":
    unittest.main()
