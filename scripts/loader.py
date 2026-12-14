"""Build Cosmo's Apple silicon APE loader with Zig's Darwin headers and linker."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

source, output = map(Path, sys.argv[1:])
code = source.read_text(encoding="utf-8")
# The original loader carries its license as a C comment. Preserve that notice
# in the stripped Mach-O too, including when extracted into a private directory.
notice = code[:code.index("*/") + 2]
if "Copyright" not in notice or "Permission to use" not in notice:
    raise SystemExit("Missing ape-m1.c license")
output.parent.mkdir(parents=True, exist_ok=True)
with TemporaryDirectory() as tmp:
    unit = Path(tmp, "ape-m1.c")
    literal = json.dumps(notice, ensure_ascii=False)
    unit.write_text(code + f"\n__attribute__((used)) static const char notice[] = {literal};\n",
                    encoding="utf-8")
    subprocess.run(["zig", "cc", "-target", "aarch64-macos.11.0.0", "-Oz", "-s",
                    unit, "-o", output], check=True)
image = output.read_bytes()
if not image.startswith(b"\xcf\xfa\xed\xfe\x0c\x00\x00\x01") or notice.encode() not in image:
    raise SystemExit("Expected an arm64 Mach-O with the ape-m1.c license")
