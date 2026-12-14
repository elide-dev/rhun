"""Seeded, offline generative tests of release parsing and ZIP inventory policy."""

import hashlib
import io
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import zipfile


def generate(seed):
    rng = random.Random(seed)
    buf = io.BytesIO()
    entries = rng.randint(1, 12)
    roots = set()
    total = 0
    stored = rng.choice([True, False])
    compression = zipfile.ZIP_STORED if stored else zipfile.ZIP_DEFLATED
    with zipfile.ZipFile(buf, "w") as archive:
        for i in range(entries):
            root = rng.choice(["lib", "bin", "share", "man", "etc"])
            roots.add(root)
            name = f"{root}/part {i}/" + rng.choice(["tool", "LICENSE", "c++", "v1.0"])
            body = rng.randbytes(rng.randint(0, 256))
            archive.writestr(zipfile.ZipInfo(name), body, compression)
            total += len(body)
    data = buf.getvalue()
    system = rng.choice(["linux", "windows", "macos"])
    cpu = rng.choice(["amd64 base", "amd64 avx2", "arm64 base"])
    skin = rng.choice(["tide", "ember", "aurora"])
    kind = "store" if stored else "zip"
    sha = hashlib.sha256(data).hexdigest()
    rows = [
        f"Fixture {seed} {rng.randrange(256)} {skin}",
        f"{system} {cpu} default {kind} {len(data)} {sha} https://example.invalid/test.zip",
        f"contents {entries} {total} {','.join(sorted(roots))}",
    ]
    newline = rng.choice(["\n", "\r\n"])
    release = (newline.join(rows) + newline).encode()
    return f"{seed} {len(release)} {len(data)}\n".encode() + release + data


def main():
    seed = int(os.getenv("FUZZ_SEED", "1"))
    runs = int(os.getenv("FUZZ_RUNS", "4096"))
    if seed < 0 or runs < 1 or seed + runs > 2**32:
        sys.exit("Use a nonnegative seed and positive run count within 32 bits")
    print(f"Testing {runs} generated ZIP and descriptor pairs from seed {seed}", flush=True)
    # Keep batches small, and reuse the same instrumented C process across cases.
    with tempfile.TemporaryDirectory(dir="build") as work:
        batch = Path(work) / "cases"
        for offset in range(0, runs, 512):
            count = min(runs - offset, 512)
            start = seed + offset
            batch.write_bytes(b"".join(generate(i) for i in range(start, start + count)))
            with batch.open("rb") as cases:
                result = subprocess.run(["build/host/check", "generated"], stdin=cases,
                                        capture_output=True, timeout=60)
            if result.returncode or result.stderr or result.stdout.strip() != str(count).encode():
                sys.stderr.buffer.write(result.stderr)
                sys.exit(f"Replay batch with FUZZ_SEED={start} FUZZ_RUNS={count} mise run fuzz")
    print("All generated inventories matched. Incorrect sizes and duplicate releases were rejected.")


if __name__ == "__main__":
    main()
