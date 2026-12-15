"""Exercise ZIP decoding and integrity checks on both sides of the block cap."""
import hashlib
from io import BytesIO
import os
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest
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
            result = subprocess.run(["build/host/check", "extract", desc, dest, root / "second", str(jobs)],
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
            else:
                self.assertIn("Failed to extract", log)
                self.assertFalse(dest.exists())
        return dest

    def dispatch(self, log):
        line = next(line for line in log.splitlines() if line.startswith("ZIP block DEFLATE "))
        self.assertIn("streaming zlib | CRC-32 ", line)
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

    def test_crc_and_exact_lengths(self):
        for size in (65537, (4 << 20) + 1, CAP + 1):
            payload = archive({"file": b"x" * size})
            for case in ("crc", "truncated", "trailing", "too short", "too long"):
                with self.subTest(size=size, case=case):
                    self.extract(damage(payload, case), jobs=16, valid=False)


if __name__ == "__main__":
    unittest.main()
