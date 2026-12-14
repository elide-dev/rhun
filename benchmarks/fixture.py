"""Prepare the Elide descriptors and an 8 MiB DEFLATE workload before timing."""
import hashlib
from pathlib import Path
import sys
import zipfile


root = Path(sys.argv[1])
# Keep the original build and help workloads byte-for-byte stable even when
# the example changes. This is a0d1ceb:examples/elide.rhun from Rhun 0.5.
legacy = Path(__file__).with_name("elide-0.5.rhun").read_bytes()
if hashlib.sha256(legacy).hexdigest() != "0d40425b04aba0081ee330f4bda7abb2a0a629f63f848faf6ba5c628161820e1":
    raise ValueError("Rhun 0.5 benchmark descriptor changed")
(root / "elide-5.rhun").write_bytes(legacy)

# The 0.5 baseline cannot parse the 23-archive release format. Recognize its
# exact descriptor and reject other unexpected workloads instead of timing
# them under either established case name.
with zipfile.ZipFile(sys.argv[2]) as installer:
    _, descriptor = installer.read("elide.run").split(b"\n", 1)
if descriptor != legacy:
    if sum(b" https://" in row for row in descriptor.splitlines()) != 23:
        raise ValueError("expected the 23-archive Elide installer")
    (root / "elide-23.rhun").write_bytes(descriptor)

archive = root / "payload.zip"
with zipfile.ZipFile(archive, "x") as package:
    for index in range(128):
        # Each file repeats an incompressible 16 KiB block four times.
        entry = zipfile.ZipInfo(f"lib/part{index:03d}")
        block = hashlib.shake_256(entry.filename.encode()).digest(16384)
        package.writestr(entry, block * 4, zipfile.ZIP_DEFLATED, compresslevel=6)

data = archive.read_bytes()
digest = hashlib.sha256(data).hexdigest()
rows = ["Fixture 1.0 39"]
for system in ("linux", "macos"):
    for arch in ("amd64", "arm64"):
        rows.append(f"{system} {arch} base default zip {len(data)} {digest} "
                    "https://example.invalid/payload.zip")
        rows.append("contents 128 8388608 lib")
(root / "release.rhun").write_text("\n".join(rows) + "\n")
