"""Verify static ELF linkage in both CPU slices of each finished APE."""
from pathlib import Path
import re
import struct

MACHINES = {62: "x86_64", 183: "aarch64"}
ELF = struct.Struct("<16sHHIQQQIHHHHHH")
PROGRAM = struct.Struct("<IIQQQQQQ")
PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3
PF_X = 1


def check(path):
    image = path.read_bytes()
    # Cosmo 5's shell stub prints each ELF header with octal escapes. The
    # program offsets refer to the APE itself. Never execute the shell stub.
    stub, end, _ = image[:4096].partition(b"exit 127\n")
    headers = re.findall(rb"printf '([^']+)' >&7", stub)
    if not image.startswith(b"MZqFpD=") or not end or len(headers) != len(MACHINES):
        raise ValueError("expected a dual-architecture APE")

    remaining = MACHINES.copy()
    for encoded in headers:
        # printf writes the low byte even for escapes above \377.
        header = re.sub(rb"\\([0-7]{1,3})", lambda m: bytes([int(m[1], 8) & 255]), encoded)
        ident, kind, cpu, version, entry, offset, _, _, size, stride, count, *_ = ELF.unpack(header)
        arch = remaining.pop(cpu, None)
        if not arch:
            raise ValueError(f"unexpected or duplicate ELF machine {cpu}")
        if (not ident.startswith(b"\x7fELF\x02\x01\x01") or kind != 2 or version != 1
                or size != ELF.size or stride != PROGRAM.size or offset < size
                or offset + count * stride > len(image)):
            raise ValueError(f"{arch}: invalid ELF64 executable or program table")

        executable = False
        for pos in range(offset, offset + count * stride, stride):
            segment, flags, start, address, _, length, *_ = PROGRAM.unpack_from(image, pos)
            # Reject the entire dynamic segment, which also rules out DT_NEEDED.
            if segment in (PT_DYNAMIC, PT_INTERP):
                name = "PT_DYNAMIC" if segment == PT_DYNAMIC else "PT_INTERP"
                raise ValueError(f"{arch}: unexpected {name}")
            if start + length > len(image):
                raise ValueError(f"{arch}: truncated segment")
            if segment == PT_LOAD and flags & PF_X and address <= entry < address + length:
                executable = True
        if not executable:
            raise ValueError(f"{arch}: no executable load segment containing the entry point")


if __name__ == "__main__":
    for name in ("rhun", "stage", "signed-stage"):
        path = Path("build", name + ".exe")
        try:
            check(path)
        except (OSError, ValueError, struct.error) as error:
            raise SystemExit(f"{path}: {error}") from error
        print(f"{path}: statically linked x86_64 and aarch64")
