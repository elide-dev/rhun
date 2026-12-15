#!/usr/bin/env python3
"""Print an optional Rhun descriptor line for a trusted, framed release file."""
import ctypes
from ctypes.util import find_library
import hashlib
import mmap
from pathlib import Path
import sys


def prefix(path):
    library = find_library("zstd")
    if not library:
        raise RuntimeError("libzstd is required to locate frame boundaries")
    frame_size = ctypes.CDLL(library).ZSTD_findFrameCompressedSize
    frame_size.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
    frame_size.restype = ctypes.c_size_t
    with path.open("rb") as src, mmap.mmap(src.fileno(), 0, access=mmap.ACCESS_COPY) as data:
        address = ctypes.addressof(ctypes.c_char.from_buffer(data))
        offset = boundary = 0
        while offset < len(data):
            size = frame_size(address + offset, len(data) - offset)
            if not 0 < size <= len(data) - offset:
                raise ValueError(f"invalid Zstandard frame at byte {offset}")
            offset += size
            if offset < len(data) and abs(2 * offset - len(data)) < abs(2 * boundary - len(data)):
                boundary = offset
        if boundary:
            with memoryview(data)[:boundary] as part:
                return f"prefix-sha256 {boundary} {hashlib.sha256(part).hexdigest()}"


if __name__ == "__main__":
    line = prefix(Path(sys.argv[1]))
    if line:
        print(line)
