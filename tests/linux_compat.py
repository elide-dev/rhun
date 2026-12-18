"""Run the shipped builder and installer against pinned Linux userlands."""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import zipfile

IMAGES = {
    "centos:7": ("2.17", "be65f488b7764ad3638f236b7b515b3678369a5124c47b8d32916d6487418ea4"),
    "debian:buster-slim": ("2.28", "bb3dc79fddbca7e8903248ab916bb775c96ec61014b3d02b4f06043b604726dc"),
    "alpine:3.18": ("musl", "de0eb0b3f2a47ba1eb89389859a9bd88b28e82f5826b6969ad604979713c2d4f"),
}

# Only /bin/sh and the image's basic utilities are needed inside the container.
CHECK = r"""
set -eu
cd /tmp
cp /fixture/rhun.exe ./rhun.exe
chmod 700 rhun.exe
for variant in exact newer fallback; do
    sh ./rhun.exe "/fixture/$variant.rhun" "$variant.exe"
done
reject() {
    if sh ./newer.exe "$@" --prefix /tmp/rejected >out 2>err; then
        echo 'unexpectedly accepted incompatible glibc' >&2
        exit 1
    fi
    cat err
    grep -Fq "requires glibc $minimum or newer ($reason)" err
    test ! -e /tmp/rejected
    test ! -s out
}
if [ "$1" = musl ]; then
    reason="could not detect glibc"
    expected=musl
else
    reason="found glibc $1"
    expected="glibc>=$1"
fi
minimum=$2
reject --plan --json
reject --libc=glibc --archive /fixture/payload.zip
reject --archive /fixture/payload.zip
sh ./exact.exe --plan --json >plan
grep -Fq "$expected" plan
sh ./fallback.exe --plan --json >plan
grep -Fq musl plan
RHUN_ZIP_BUFFER_MIB=0 sh ./fallback.exe --archive /fixture/payload.zip --prefix /tmp/static --trace
sh ./exact.exe --archive /fixture/payload.zip --prefix /tmp/exact --trace
cmp /fixture/reference /tmp/static/bin/data
cmp /fixture/reference /tmp/exact/bin/data
"""


def exercise(engine, tag, version, digest):
    print(f"Checking {tag} ({version})", flush=True)
    with TemporaryDirectory(dir="build") as tmp:
        root = Path(tmp).resolve()
        shutil.copyfile("build/rhun.exe", root / "rhun.exe")
        (root / "check.sh").write_text(CHECK)
        data = bytes(range(256)) * 4096
        (root / "reference").write_bytes(data)
        with zipfile.ZipFile(root / "payload.zip", "w", zipfile.ZIP_DEFLATED) as z:
            z.writestr("bin/data", data)
        payload = (root / "payload.zip").read_bytes()
        row = f"zip {len(payload)} {hashlib.sha256(payload).hexdigest()} https://example.invalid/app.zip"
        floor = "2.17" if version == "musl" else f"2.{int(version.split('.')[1]) + 1}"
        exact = "musl" if version == "musl" else f"glibc>={version}"
        for name, abis in (("exact", [exact]), ("newer", [f"glibc>={floor}"]),
                           ("fallback", [f"glibc>={floor}", "musl"])):
            rows = "".join(f"linux {arch} base default {abi} {row}\n"
                           for arch in ("amd64", "arm64") for abi in abis)
            (root / f"{name}.rhun").write_text("Compat 1 39\n" + rows)
        isolation = ["--network=none"] if engine == "docker" else []
        image = f"docker.io/library/{tag}@sha256:{digest}"
        subprocess.run([engine, "run", "--rm", *isolation, "-m", "512M", "-v", f"{root}:/fixture:ro",
                        image, "/bin/sh", "/fixture/check.sh", version, floor], check=True, timeout=180)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--engine", choices=["docker", "container"], default="docker")
    args = parser.parse_args()
    for image, (version, digest) in IMAGES.items():
        exercise(args.engine, image, version, digest)
