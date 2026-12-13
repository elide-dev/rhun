"""Scope the Cosmo 5 APE shell loader to one invocation, before signing."""
from pathlib import Path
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
path = Path(sys.argv[1])
image = path.read_bytes()
end = image.index(b'exit 127\n', 0, 4096)
stub = image[:end]
if stub.count(cache) != 1 or stub.count(launch) != 5 or len(private) > len(cache):
    raise SystemExit("Unexpected Cosmo 5.0.0 shell loader")
stub = stub.replace(cache, private.ljust(len(cache))).replace(launch, wait)
if len(stub) != end:
    raise SystemExit("Invalid shell loader layout")
path.write_bytes(stub + image[end:])
