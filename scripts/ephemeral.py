"""Replace the Cosmo 5 shell launcher before signing, preserving both APE slices."""
import gzip
from io import BytesIO
from pathlib import Path
import re
import struct
import sys
from zipfile import ZipFile, ZipInfo

BLOCK = 128


def copy(offset, size):
    # Keep dd's byte-at-a-time reads to a short tail. Appending alignment
    # padding to a signed Mach-O would invalidate its code signature.
    if offset % BLOCK:
        raise SystemExit("Misaligned APE loader")
    blocks, tail = divmod(size, BLOCK)
    command = f'dd if="$o" bs={BLOCK} skip={offset // BLOCK} count={blocks}'
    if tail:
        command += f' && dd if="$o" bs=1 skip={offset + blocks * BLOCK} count={tail}'
    return command


path, source, loader = map(Path, sys.argv[1:])
image = bytearray(path.read_bytes())
start = image.index(b'o=$(command -v "$0")\n', 0, 4096)
end = image.index(b'exit 127\n', start, 4096)
stub = image[start:end]

# The APE loaders scan for these exact strings to recover the two ELF headers.
# Keep them as comments and discard all code that could rewrite the executable.
headers = re.findall(rb"^printf '[^']+' >&7$", stub, re.M)
slots = re.findall(rb'dd if="\$o" skip=(\d+) +count=(\d+) +bs=1 2>/dev/null \| gzip -dc', stub)
if len(headers) != 2 or len(slots) != 4 or slots[0] != slots[2] or b".ape-1.10" not in stub:
    raise SystemExit("Unexpected Cosmo 5 APE shell loader")

# Verify each compressed region before reusing the contiguous space between
# the executable slices and the ZIP. Intel Mac and Linux share the x86 code.
sdk = source.parent
x86 = (sdk / "ape-x86_64.elf").read_bytes()
arm = (sdk / "ape-aarch64.elf").read_bytes()
intel = (sdk / "ape-x86_64.macho").read_bytes()
if intel[512:] != x86[512:]:
    raise SystemExit("Unexpected Intel Mac loader layout")
first = limit = int(slots[0][0])
for slot, expected in ((slots[0], x86), (slots[3], arm), (slots[1], source.read_bytes())):
    offset, size = map(int, slot)
    if offset != limit or gzip.decompress(image[offset:offset + size]) != expected:
        raise SystemExit("Embedded APE loader does not match the toolchain")
    limit += size

position = first
image[first:limit] = bytes(limit - first)


def place(data):
    global position
    offset = position + (-position % BLOCK)
    position = offset + len(data)
    if position > limit:
        raise SystemExit("Bundled loaders exceed the Cosmo slot")
    image[offset:position] = data
    return offset


linux_x86 = place(x86)
linux_arm = place(arm)
mac_x86 = place(intel[:512])

# The larger, precompiled Apple silicon loader gets one stored ZIP entry.
# Align its data with a ZIP extra field. Existing file offsets stay fixed.
binary = BytesIO(image)
apple = loader.read_bytes()
with ZipFile(binary, "a") as archive:
    if min(item.header_offset for item in archive.infolist()) != limit:
        raise SystemExit("Unexpected APE ZIP layout")
    entry = ZipInfo(".ape-m1")
    data_start = archive.start_dir + 30 + len(entry.filename)  # Local ZIP header and ASCII name.
    padding = -(data_start + 4) % BLOCK
    entry.extra = struct.pack("<HH", 0xFFFF, padding) + bytes(padding)
    archive.writestr(entry, apple)
    mac_arm = entry.header_offset + len(entry.FileHeader())

script = b"".join(b"# " + header + b"\n" for header in headers)
script += f'''[ "$1" != --assimilate ] || exit 1
o=$0
[ -r "$o" ] || o=$(command -v "$0") || exit 1
type ape >/dev/null 2>&1 && exec ape "$o" "$@"
d=$(mktemp -d "${{TMPDIR:-/tmp}}/s.XXXXXXXX") || exit 1
trap 'rm -rf -- "$d"' 0
trap : 1 2 15
t=$d/a
case "$(uname -sm)" in
"Linux x86_64"|"Linux amd64") {copy(linux_x86, len(x86))} ;;
"Linux aarch64"|"Linux arm64") {copy(linux_arm, len(arm))} ;;
"Darwin x86_64") {copy(mac_x86, 512)} && {copy(linux_x86 + 512, len(x86) - 512)} ;;
"Darwin arm64") {copy(mac_arm, len(apple))} ;;
*) exit 127 ;;
esac >"$t" 2>/dev/null || exit 1
chmod 700 "$t" || exit 1
"$t" "$o" "$@"
exit
'''.encode()
if len(script) > end - start:
    raise SystemExit("Shell launcher exceeds the Cosmo slot")
binary.seek(start)
binary.write(script.ljust(end - start))
path.write_bytes(binary.getbuffer())
