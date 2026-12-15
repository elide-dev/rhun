"""Compare the exact installer objects and a forced-portable build."""
import hashlib
import json
from pathlib import Path
import platform
import subprocess
import sys


def check(exe, portable):
    vectors = json.loads(Path("build/hash/blake3/test_vectors/test_vectors.json").read_text())
    cases = {case["input_len"]: case["hash"][:64] for case in vectors["cases"]}
    # Cross the installer's 1 MiB read boundary. Generated with b3sum 1.5.4.
    cases[(1 << 20) + 73] = "2cba7ec63c6f33d28ac9af02c81751d1268563f1535729a7840a95fd0ca1bcd9"
    data = bytes(range(251)) * (1 + max(cases) // 251)
    cmd = (["sh"] if exe.endswith(".exe") else []) + [exe]
    result = subprocess.run(cmd, input="".join(f"{n}\n" for n in cases),
                            capture_output=True, check=True, text=True, timeout=30)
    names, *rows = result.stdout.splitlines()
    for (n, b3), row in zip(cases.items(), rows, strict=True):
        assert row == f"{hashlib.sha256(data[:n]).hexdigest()} {b3}", (n, row)
    sha, blake3 = names.split(" / ")
    if portable:
        assert (sha, blake3) == ("mbedTLS", "portable"), names
    elif platform.machine() in ("arm64", "aarch64"):
        assert blake3 == "NEON", names
        if sys.platform == "darwin" or "sha2" in Path("/proc/cpuinfo").read_text().split():
            assert sha == "ARM SHA2", names
    else:
        assert blake3 in ("SSE2", "SSE4.1", "AVX2", "AVX-512"), names
        if sys.platform == "linux":
            flags = set(Path("/proc/cpuinfo").read_text().split())
            if {"sha_ni", "ssse3", "sse4_1"} <= flags:
                assert sha == "SHA-NI", names
            if {"avx512f", "avx512vl"} <= flags:
                assert blake3 == "AVX-512", names
            elif "avx2" in flags:
                assert blake3 == "AVX2", names
    print(f"{names} passed {len(cases)} single and split vectors")


if __name__ == "__main__":
    check(sys.argv[1], False)
    check(sys.argv[2], True)
