"""Emit independent 32 MiB Zstandard frames in tar order."""
from concurrent.futures import ThreadPoolExecutor
import os
import subprocess
import sys

FRAME = 32 << 20


def compress(chunk):
    return subprocess.check_output(
        ["zstd", "-q", "-19", "--single-thread", f"--stream-size={len(chunk)}", "-c"],
        input=chunk)


def encode(source, output):
    workers = min(4, os.cpu_count() or 1)
    with ThreadPoolExecutor(workers) as pool:
        pending = []
        while chunk := source.read(FRAME):
            pending.append(pool.submit(compress, chunk))
            if len(pending) == workers:
                output.write(pending.pop(0).result())
        for job in pending:
            output.write(job.result())


if __name__ == "__main__":
    with open(sys.argv[1], "rb") as source:
        encode(source, sys.stdout.buffer)
