"""Exercise foreign ZIPs on this host without executing their contents."""
from pathlib import Path
from tempfile import TemporaryDirectory
from test import OS, ARCH, BUILDER, run

header, *rows = Path("examples/elide.rhun").read_text().splitlines()
for i, row in enumerate(rows):
    if not row.startswith(("linux ", "macos ", "windows ")):
        continue
    if i + 1 < len(rows) and rows[i+1].startswith("contents "):
        row += "\n" + rows[i+1]
    name = row.splitlines()[0].rsplit("/", 1)[1]
    print(name, flush=True)
    with TemporaryDirectory(dir="build") as tmp:
        root = Path(tmp)
        desc = root / "foreign.rhun"
        desc.write_text(f"{header}\n{OS} {ARCH} base default " + row.split(" ", 4)[4])
        exe = root / "test.exe"
        run(BUILDER, desc, exe)
        run(exe, "--archive", Path("build/assets") / header.split()[1] / name, "--prefix", root / "result")
        binary = "elide.exe" if name.startswith("elide.windows") else "elide"
        if not (root / "result/bin" / binary).is_file():
            raise ValueError(name)
