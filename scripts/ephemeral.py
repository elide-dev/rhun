"""Scope the Cosmo 5 APE shell loader to one invocation, before signing."""
import gzip
from pathlib import Path
import re
import sys

# The loader's location and the Mach-O/ELF offsets are part of the executable
# layout. Replace only the pinned shell stanzas, keeping their lengths exact.
cache = b'''[ x"$1" != x--assimilate ] && type ape >/dev/null 2>&1 && exec ape "$o" "$@"
t="${TMPDIR:-${HOME:-.}}/.ape-1.10"
[ x"$1" != x--assimilate ] && [ -x "$t" ] && exec "$t" "$o" "$@"
'''
private = b'''[ "$1" != --assimilate ]||exit 1
type ape >/dev/null 2>&1&&exec ape "$o" "$@"
d=$(mktemp -d "${TMPDIR:-/tmp}/s.XXXXXXXX")||exit 1
trap 'rm -rf -- "$d"' 0
trap : 1 2 15
t=$d/a
'''
launch = b'exec "$t" "$o" "$@"'
wait = b'"$t" "$o" "$@";exit'
compile_m1 = b'''if ! type cc >/dev/null 2>&1; then
echo "$0: please run: xcode-select --install" >&2
exit 1
fi
mkdir -p "${t%/*}" ||exit
dd if="$o" @slot@bs=1 2>/dev/null | gzip -dc >"$t.c.$$" ||exit
mv -f "$t.c.$$" "$t.c" ||exit
cc -w -O -o "$t.$$" "$t.c" ||exit
'''

path, source, loader = map(Path, sys.argv[1:])
image = path.read_bytes()
end = image.index(b'exit 127\n', 0, 4096)
stub = image[:end]
if stub.count(cache) != 1 or stub.count(launch) != 5 or len(private) > len(cache):
    raise SystemExit("Unexpected APE 1.10 shell loader")
stub = stub.replace(cache, private.ljust(len(cache))).replace(launch, wait)

# Cosmo embeds compressed C for compilation at startup. Reuse exactly that
# slot for the precompiled loader. Never move the following ZIP or ELF data.
pattern = re.escape(compile_m1).replace(b"@slot@", rb"skip=(\d+) +count=(\d+) +")
match = re.search(pattern, stub)
if not match or stub.count(b'cc -w') != 1:
    raise SystemExit("Unexpected Apple silicon loader")
offset, size = map(int, match.groups())
if offset < end or gzip.decompress(image[offset:offset + size]) != source.read_bytes():
    raise SystemExit("Embedded ape-m1.c does not match the toolchain")
payload = gzip.compress(loader.read_bytes(), compresslevel=9, mtime=0)
if len(payload) > size:
    raise SystemExit("Compiled Apple silicon loader exceeds its APE slot")
extract = f'''dd if="$o" skip={offset} count={len(payload)} bs=1 2>/dev/null | gzip -dc >"$t.$$" ||exit
chmod 755 "$t.$$" ||exit
'''.encode()
stub = stub.replace(match[0], extract.ljust(len(match[0])))
if len(stub) != end:
    raise SystemExit("Invalid shell loader layout")
path.write_bytes(stub + image[end:offset] + payload.ljust(size, b'\0') + image[offset + size:])
