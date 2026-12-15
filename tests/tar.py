"""Offline tar cases for the APE installer and the instrumented host reader."""
import gzip
import hashlib
import json
from io import BytesIO
import lzma
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import unittest
import zlib

from test import ARCH, BUILDER, OS, run

DATA = b"example" * 20000
LONG = "share/" + "a" * 120 + ".txt"
# zstd -c over DATA on stdin. No declared size, two compressed blocks and
# a frame checksum. Keep the fixtures runnable on Python before 3.14.
COMPRESSED = bytes.fromhex("28b52ffd04587c0000386578616d706c650100f6ffca8b1145000008700100dc8207424a4aa4c7")


def zstd_frame(data):
    """Single-segment Zstandard frame with raw blocks."""
    result = bytearray(struct.pack("<IBI", 0xFD2FB528, 0xA0, len(data)))
    while data:
        block, data = data[:131072], data[131072:]
        result.extend(((len(block) << 3) | int(not data)).to_bytes(3, "little"))
        result.extend(block)
    return bytes(result)


def crc(data):
    return struct.pack("<I", zlib.crc32(data))


def xz_blocks(raw, check, edit=None):
    """Join five liblzma blocks with a single XZ Index and Stream Footer."""
    offsets = (0, 131, 1732, 81111, len(raw) - 17, len(raw))
    blocks = bytearray()
    index = bytearray(b"\x00\x05")
    for start, end in zip(offsets, offsets[1:]):
        stream = lzma.compress(raw[start:end], check=check, preset=1)
        backward, = struct.unpack("<I", stream[-8:-4])
        pos = len(stream) - 12 - (backward + 1) * 4
        blocks.extend(stream[12:pos])
        # Both sizes are nonzero, so no complete VLI ends in 0x00.
        index.extend(stream[pos + 2:-16].rstrip(b"\x00"))
    if edit:
        edit(blocks, index)
    index.extend(bytes(-len(index) % 4))
    footer = struct.pack("<I", len(index) // 4) + stream[6:8]
    return stream[:12] + blocks + index + crc(index) + crc(footer) + footer + b"YZ"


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
    def fixture(self, fmt, data, contents="", valid=True, jobs=None):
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
            budget = [str(jobs)] if jobs else []
            out = subprocess.run(["build/host/check", "extract", desc, dest, root / "second", *budget],
                                 input=data, capture_output=True)
            self.assertEqual(out.returncode, int(not valid), out.stderr)
            if not valid:
                self.assertNotIn(b"Sanitizer", out.stderr)
                self.assertNotIn(b"runtime error:", out.stderr)
                self.assertIn(b"archive rejected", out.stderr)
        else:
            run(BUILDER, desc, exe)
            args = ["--archive", payload, "--prefix", dest]
            if jobs:
                args.extend(["--jobs", str(jobs)])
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
                    for fmt, size in (("tgz", 95), ("txz", 70), ("zip", 100), ("tzst", 130))]
            desc.write_text("Example 1 39\n" + "\n".join(rows) + "\n")
            run(BUILDER, desc, exe)
            for args, expected in ((["--mbps=10"], "txz"), (["--archive", "app.tgz"], "tgz"),
                                   (["--archive", "app.tar.zst"], "tzst"),
                                   (["--archive", "app.TZST"], "tzst"),
                                   (["--installer-format=.tar.zstd"], "tzst"),
                                   (["--installer-format=zip"], "zip")):
                plan = json.loads(run(exe, "--plan", "--json", *args).splitlines()[0])
                self.assertEqual(plan["format"], expected)
            run(exe, "--plan", "--installer-format=bzip2", ok=False)

    @unittest.skipIf(os.environ.get("RHUN_TAR_HOST"), "requires the installer CLI")
    def test_prefer_close_formats(self):
        with TemporaryDirectory() as tmp:
            desc = Path(tmp) / "example.rhun"
            exe = Path(tmp) / "installer.exe"
            rows = [f"{OS} {ARCH} base default {fmt} {size} {str(i) * 64} https://example.invalid/a.{fmt}"
                    for i, (fmt, size) in enumerate((("zip", 1000), ("tgz", 1010), ("txz", 1020), ("tzst", 1100)))]
            for order in (rows, rows[::-1]):
                desc.write_text("Example 1 39\n" + "\n".join(order) + "\n")
                run(BUILDER, desc, exe)
                for flags, expected in (([], "tzst"), (["--archive", "local.zip"], "zip"),
                                        (["--install-digest", "2" * 64], "txz"),
                                        (["--installer-format=tgz"], "tgz")):
                    plan = json.loads(run(exe, "--plan", "--json", "--no-banner", *flags))
                    self.assertEqual(plan["format"], expected)
                exe.unlink()

    def test_streams(self):
        link = None if os.name == "nt" else "../bin/tool"
        expanded = len(DATA) + 4 + len(link or "")
        for fmt, compress, tar_format in (("tgz", gzip.compress, tarfile.PAX_FORMAT),
                                           ("txz", lzma.compress, tarfile.GNU_FORMAT),
                                           ("tzst", zstd_frame, tarfile.PAX_FORMAT)):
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
                for broken in (data[:-1], data + b"extra", data[:-1] + bytes([data[-1] ^ 1])):
                    self.fixture(fmt, broken, valid=False)

    def test_gzip_members(self):
        raw = archive(link=None)
        first = gzip.compress(raw[:509]) + gzip.compress(b"")
        last = gzip.compress(raw[509:])
        dest = self.fixture("tgz", first + last)
        self.assertEqual((dest / "bin/tool").read_bytes(), DATA)
        self.fixture("tgz", first + last[:-1], valid=False)
        self.fixture("tgz", first + last[:-8] + bytes(8), valid=False)

    def test_zstd_frames(self):
        before, after = archive(link=None).split(DATA)
        # Frame boundaries can fall inside a header, file or padding. Insert
        # a skippable record like the index emitted by parallel compressors.
        metadata = struct.pack("<III", 0x184D2A50, 4, len(COMPRESSED))
        prefix = zstd_frame(before[:173]) + zstd_frame(before[173:]) + metadata
        suffix = zstd_frame(after[:287]) + zstd_frame(after[287:])
        for jobs in (1, 2, 4):
            with self.subTest(jobs=jobs):
                dest = self.fixture("tzst", prefix + COMPRESSED + suffix, jobs=jobs)
                self.assertEqual((dest / "bin/tool").read_bytes(), DATA)
                self.assertEqual((dest / LONG).read_bytes(), b"text")
        corrupt = COMPRESSED[:-1] + bytes([COMPRESSED[-1] ^ 1])
        large_window = COMPRESSED[:5] + b"\x88" + COMPRESSED[6:]  # 128 MiB
        for bad in (corrupt, large_window, COMPRESSED[:-3], b"junk"):
            for jobs in (1, 4):
                self.fixture("tzst", prefix + bad + suffix, valid=False, jobs=jobs)

    @unittest.skipUnless(shutil.which("zstd"), "requires zstd")
    def test_release_frames(self):
        # Cut a regular file across two complete frames and a short tail.
        raw = BytesIO()
        body = b"a" * (32 << 20) + b"tail"
        with tarfile.open(fileobj=raw, mode="w") as tar:
            for name, content in (("bin/tool", DATA), (LONG, b"text"), ("large", body)):
                info = tarfile.TarInfo(name)
                info.size = len(content)
                tar.addfile(info, BytesIO(content))
        raw.seek(0)
        data = b"".join(subprocess.run(
            ["zstd", "-qc", f"--stream-size={len(chunk)}"], input=chunk,
            stdout=subprocess.PIPE, check=True).stdout
            for chunk in iter(lambda: raw.read(16 << 20), b""))
        for jobs in (1, 2):
            dest = self.fixture("tzst", data, jobs=jobs)
            self.assertEqual((dest / "large").read_bytes(), body)
            self.fixture("tzst", data[:-1], jobs=jobs, valid=False)

    def test_xz_blocks(self):
        raw = archive(link=None)
        for check in (lzma.CHECK_NONE, lzma.CHECK_CRC32, lzma.CHECK_CRC64, lzma.CHECK_SHA256):
            data = xz_blocks(raw, check)
            self.assertEqual(lzma.decompress(data), raw)
            for jobs in (1, 2, 4):
                with self.subTest(jobs=jobs, check=check):
                    dest = self.fixture("txz", data, jobs=jobs)
                    self.assertEqual((dest / "bin/tool").read_bytes(), DATA)
                    self.assertEqual((dest / LONG).read_bytes(), b"text")

        def corrupt_check(blocks, index):
            blocks[-1] ^= 1

        def wrong_size(blocks, index):
            index[-1] += 1

        def wrong_unpadded(blocks, index):
            index[2] ^= 1

        def noncanonical_count(blocks, index):
            index[1:2] = b"\x85\x00"

        def large_dictionary(blocks, index):
            blocks[4] = 30  # 128 MiB, exceeds the streaming decoder's limit.
            blocks[8:12] = crc(blocks[:8])

        for edit in (corrupt_check, wrong_size, wrong_unpadded, noncanonical_count, large_dictionary):
            bad = xz_blocks(raw, lzma.CHECK_CRC64, edit)
            for jobs in (1, 4):
                with self.subTest(jobs=jobs, edit=edit.__name__):
                    self.fixture("txz", bad, valid=False, jobs=jobs)

    @unittest.skipUnless(shutil.which("xz"), "requires the xz command")
    def test_xz_threaded_compressor(self):
        # Incompressible bytes cross the decoder's incremental input windows.
        body = random.Random(7).randbytes(len(DATA))
        raw = archive(link=None).replace(DATA, body)
        data = subprocess.check_output(["xz", "-T2", "--block-size=32KiB", "-c"], input=raw)
        dest = self.fixture("txz", data, jobs=2)
        self.assertEqual((dest / "bin/tool").read_bytes(), body)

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
