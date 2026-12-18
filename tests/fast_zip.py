"""Exercise ZIP decoding and integrity checks on both sides of the block cap."""
import hashlib
from io import BytesIO
import os
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import zipfile

from test import ARCH, BUILDER, OS, run


CAP = 24 << 20  # 384 MiB shared by sixteen workers
HOST = os.environ.get("RHUN_ZIP_HOST")


def archive(files):
    buf = BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in files.items():
            z.writestr(name, data, zipfile.ZIP_STORED if name == "stored" else None)
    return buf.getvalue()


def damage(data, case):
    # Keep the ZIP directory and envelope valid, including the signed length
    # and digest supplied to the installer. Force rejection by a worker.
    out = bytearray(data)
    central, = struct.unpack_from("<I", out, len(out) - 6)
    if case == "trailing":
        out[central:central] = b"x"
        central += 1
        struct.pack_into("<I", out, len(out) - 6, central)
    field, delta = {"crc": (14, 1), "truncated": (18, -1), "trailing": (18, 1),
                    "too short": (22, -1), "too long": (22, 1)}[case]
    for offset in (field, central + 2 + field):
        value, = struct.unpack_from("<I", out, offset)
        struct.pack_into("<I", out, offset, (value + delta) & 0xffffffff)
    return out


class FastZip(unittest.TestCase):
    def extract(self, payload, jobs=4, valid=True):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        desc, exe, src, dest = (root / name for name in ("release", "app.exe", "app.zip", "tree"))
        desc.write_text(f"Test 1 39\n{OS} {ARCH} base default zip {len(payload)} "
                        f"{hashlib.sha256(payload).hexdigest()} https://example.invalid/app.zip\n")
        if HOST:
            with zipfile.ZipFile(BytesIO(payload)) as z:
                files = sum(not entry.is_dir() and (entry.external_attr >> 28) != 0o12
                            for entry in z.infolist())
            result = subprocess.run(["build/host/check", "extract", desc, dest, root / "second",
                                     str(jobs), str(min(files, jobs))],
                                    input=payload, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, int(not valid), result.stderr)
            self.assertNotIn(b"Sanitizer", result.stderr)
            self.assertNotIn(b"runtime error:", result.stderr)
            if not valid:
                self.assertIn(b"archive rejected", result.stderr)
        else:
            src.write_bytes(payload)
            run(BUILDER, desc, exe)
            log = run(exe, "--archive", src, "--prefix", dest, "--jobs", str(jobs),
                      "--trace", ok=valid)
            self.assertFalse(list(root.glob("tree.install-*")))
            if valid:
                self.dispatch(log)
                self.trace = log
            else:
                self.assertIn("Failed to extract", log)
                self.assertFalse(dest.exists())
        return dest

    def dispatch(self, log):
        line = next(line for line in log.splitlines() if line.startswith("ZIP block DEFLATE "))
        simd = "NEON" if ARCH == "arm64" else "SSE2"
        self.assertIn(f"streaming zlib-ng {simd} | CRC-32 ", line)
        if ARCH == "arm64":
            self.assertIn("DEFLATE NEON", line)
        if OS != "linux" or not Path("/proc/cpuinfo").exists():
            return
        cpu = Path("/proc/cpuinfo").read_text()
        features = next((s.split(":", 1)[1] for s in cpu.splitlines()
                         if s.startswith(("flags", "Features"))), "")
        flags = set(features.split())
        if ARCH == "arm64" and {"crc32", "pmull"} <= flags:
            self.assertIn("PMULL", line)
        if {"bmi1", "bmi2", "abm", "ssse3"} <= flags:
            self.assertIn("DEFLATE BMI2+SSSE3", line)
        if {"avx2", "pclmulqdq", "vpclmulqdq", "sse4_1"} <= flags:
            level = "AVX-512" if {"avx512bw", "avx512vl"} <= flags else "AVX2"
            self.assertIn(f"CRC-32 {level} VPCLMULQDQ", line)

    @patch.dict(os.environ, {"RHUN_ZIP_BUFFER_MIB": "384"})
    def test_parallel_blocks_and_stream(self):
        sizes = (0, 10, 65536, 65537, 170001, 400002, (4 << 20) + 1, CAP, CAP + 1)
        files = {f"tree/file{i}": bytes([65 + i]) * size for i, size in enumerate(sizes)}
        files["stored"] = b"stored" * 8000
        payload = archive(files)
        for jobs in ((16,) if HOST else (2, 16)):
            with self.subTest(jobs=jobs):
                dest = self.extract(payload, jobs=jobs)
                for path, body in files.items():
                    self.assertEqual((dest / path).read_bytes(), body)

    def test_shared_and_empty_directories(self):
        files = {f"pkg/{i % 4}/data/file{i}": bytes([i]) for i in range(128)}
        files.update({"pkg/0/data/": b"", "pkg/0/empty/": b"", "pkg/0/item": b"a",
                      "pkg/01/item": b"b", "pkg-1/item": b"c", "top": b"d"})
        dest = self.extract(archive(files), jobs=1)
        for path, body in files.items():
            if path.endswith("/"):
                self.assertTrue((dest / path).is_dir())
            else:
                self.assertEqual((dest / path).read_bytes(), body)
        dest = self.extract(archive({"empty/nested/": b""}), jobs=16)
        self.assertTrue((dest / "empty/nested").is_dir())

    @unittest.skipIf(OS == "windows", "Windows rejects archive symlinks")
    def test_link_targets_in_sorted_inventory(self):
        buf = BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            for name in ("pkg-old/file", "pkg/file", "pkg.file", "pkg/sub/file"):
                z.writestr(name, name)
            for i, target in enumerate(("../pkg/file", "../pkg-old/file", "../pkg.file")):
                info = zipfile.ZipInfo(f"bin/link{i}")
                info.external_attr = 0o120777 << 16
                z.writestr(info, target)
        dest = self.extract(buf.getvalue(), jobs=8)
        for i, name in enumerate(("pkg/file", "pkg-old/file", "pkg.file")):
            self.assertEqual((dest / f"bin/link{i}").read_text(), name)

    @patch.dict(os.environ)
    def test_automatic_budget(self):
        os.environ.pop("RHUN_ZIP_BUFFER_MIB", None)
        payload = archive({"file": b"small"})
        for setting in (None, "bad"):
            if setting:
                os.environ["RHUN_ZIP_BUFFER_MIB"] = setting
            self.extract(payload)
            if not HOST:
                self.assertRegex(self.trace, r"ZIP block buffer budget [0-9]+ MiB \((physical|cgroup|fallback)\)")

    def test_buffer_budget(self):
        body = b"x" * ((1 << 20) + 1)
        payload = archive({"file": body, "empty": b""})
        for setting, expected in (("0", 0), ("2", 2), ("999", 384)):
            with self.subTest(setting=setting), patch.dict(os.environ, {"RHUN_ZIP_BUFFER_MIB": setting}):
                dest = self.extract(payload, jobs=2)
                self.assertEqual((dest / "file").read_bytes(), body)
                self.assertEqual((dest / "empty").read_bytes(), b"")
                if not HOST:
                    self.assertIn(f"ZIP block buffer budget {expected} MiB (override)", self.trace)
        with patch.dict(os.environ, {"RHUN_ZIP_BUFFER_MIB": "0"}):
            self.extract(damage(archive({"file": b"small"}), "crc"), jobs=1, valid=False)

    def test_large_stored_crc(self):
        data = b"stored" * 400000
        payload = archive({"stored": data})
        self.assertEqual((self.extract(payload, jobs=16) / "stored").read_bytes(), data)
        self.extract(damage(payload, "crc"), jobs=16, valid=False)

    @patch.dict(os.environ, {"RHUN_ZIP_BUFFER_MIB": "384"})
    def test_crc_and_exact_lengths(self):
        for size in (65537, (4 << 20) + 1, CAP + 1):
            payload = archive({"file": b"x" * size})
            for case in ("crc", "truncated", "trailing", "too short", "too long"):
                with self.subTest(size=size, case=case):
                    self.extract(damage(payload, case), jobs=16, valid=False)


if __name__ == "__main__":
    unittest.main()
