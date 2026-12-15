"""Check the release producer with the CLI decoder and both Rhun paths."""
import io
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

import tar as fixtures


@unittest.skipUnless(shutil.which("zstd"), "producer requires zstd")
class Profile(unittest.TestCase):
    fixture = fixtures.CompressedTar.fixture

    def test_profile(self):
        raw = io.BytesIO()
        with tarfile.open(fileobj=raw, mode="w") as tar:
            filler = tarfile.TarInfo("data")
            filler.size = 64 << 20
            tar.addfile(filler, io.BytesIO(b"a" * (32 << 20) + b"b" * (32 << 20)))
            for path, data in (("bin/tool", fixtures.DATA), (fixtures.LONG, b"text")):
                info = tarfile.TarInfo(path)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "input.tar"
            path.write_bytes(raw.getvalue())
            encoded = subprocess.check_output([sys.executable, "scripts/zstd_frames.py", path])
        self.assertEqual(subprocess.check_output(["zstd", "-qdc"], input=encoded), raw.getvalue())
        self.assertEqual(encoded.count(b"\x28\xb5\x2f\xfd"), 3)
        for jobs in (1, 2):
            dest = self.fixture("tzst", encoded, jobs=jobs)
            self.assertEqual((dest / "data").read_bytes(), b"a" * (32 << 20) + b"b" * (32 << 20))
            self.fixture("tzst", encoded[:-1], jobs=jobs, valid=False)


if __name__ == "__main__":
    unittest.main()
