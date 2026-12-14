"""Prepare the Elide descriptor and an 8 MiB DEFLATE workload before timing."""
import hashlib
from pathlib import Path
import sys
import zipfile


root = Path(sys.argv[1])
# CI may compare a builder from before the latest descriptor format change.
# Use its paired installer and omit the builder-generated stage binding.
with zipfile.ZipFile(sys.argv[2]) as installer:
    _, descriptor = installer.read("elide.run").split(b"\n", 1)
    (root / "elide.rhun").write_bytes(descriptor)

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
