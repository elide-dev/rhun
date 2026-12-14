"""Exercise each release archive on this host without executing its contents."""
from pathlib import Path
from tempfile import TemporaryDirectory
from test import OS, ARCH, BUILDER, run

header, *rows = Path("examples/elide.rhun").read_text().splitlines()
for i, row in enumerate(rows):
    if not row.startswith(("linux ", "macos ", "windows ", "component ")):
        continue
    # Discard foreign host, component and libc requirements. Keep the codec,
    # exact byte count, digest, source URL and signed inventory.
    payload = " ".join(row.split()[-4:])
    name = payload.rsplit("/", 1)[1]
    if i + 1 < len(rows) and rows[i + 1].startswith("contents "):
        payload += "\n" + rows[i + 1]
    print(name, flush=True)
    with TemporaryDirectory(dir="build") as tmp:
        root = Path(tmp)
        desc = root / "foreign.rhun"
        desc.write_text(f"{header}\n{OS} {ARCH} base default {payload}\n")
        exe = root / "test.exe"
        run(BUILDER, desc, exe)
        run(exe, "--archive", Path("build/assets") / header.split()[1] / name, "--prefix", root / "result")
        binary = "elide.exe" if ".windows-" in name else "elide"
        if not (root / "result/bin" / binary).is_file():
            raise ValueError(name)
