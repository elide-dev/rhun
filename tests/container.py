"""Inside the disposable Linux container, compare every installed path with the ZIP."""
import hashlib
import json
import os
from pathlib import Path
import platform
import stat
import subprocess
import zipfile

root = Path("/tmp/install")
root.mkdir()
dest = root / "elide"
installer = Path("/input/installer.exe")
archive = Path("/input/payload.zip")
arch = {"aarch64": "arm64", "x86_64": "amd64"}[platform.machine()]
source = Path("/input/release.rhun").read_bytes()
version = source.splitlines()[0].split()[1].decode()
with zipfile.ZipFile(installer) as app:
    assert app.read("elide.run").split(b"\n", 1)[1] == source
    assert app.read("elide.run.sig")

cmd = ["sh", installer, "--require-attestation", "--archive", archive, "--prefix", dest]
plan = json.loads(subprocess.check_output([*cmd, "--plan", "--json"]))
assert plan["signed"] and plan["attested"]
assert plan["destination"] == str(dest)
assert plan["source"] == "elide-dev/runtime"
with zipfile.ZipFile(archive) as z:
    assert plan["inventory"]["entries"] == len(z.infolist())
    assert plan["inventory"]["expanded_bytes"] == sum(e.file_size for e in z.infolist())
    assert set(plan["inventory"]["roots"]) == {entry.split("/", 1)[0] for entry in z.namelist()}
assert not dest.exists()
p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
print(p.stdout, flush=True)
p.check_returncode()
assert "OpenPGP signature and stage SHA-256 verified" in p.stdout
assert f"linux-{arch} base | default zip" in p.stdout
assert set(root.iterdir()) == {dest}
assert {p.name for p in dest.iterdir()} == {
    "bin", "lib", "conf", "include", "doc", "release", "README.txt", "LICENSE.txt"
}
assert (dest / "bin/elide").is_file() and os.access(dest / "bin/elide", os.X_OK)
assert (dest / "lib/modules").is_file()
assert (dest / "lib/security/cacerts").is_file()
retry = subprocess.run(cmd, capture_output=True, text=True)
assert retry.returncode and "destination must be new" in retry.stderr
expected = set()
files = links = 0
with zipfile.ZipFile(archive) as z:
    for entry in z.infolist():
        path = dest / entry.filename
        expected.add(path)
        expected.update(parent for parent in path.parents if dest in parent.parents)
        actual = path.lstat()
        mode = entry.external_attr >> 16
        if entry.is_dir():
            assert stat.S_ISDIR(actual.st_mode), path
        elif stat.S_ISLNK(mode):
            assert path.is_symlink() and os.readlink(path) == z.read(entry).decode(), path
            assert path.resolve().is_relative_to(dest), path
            links += 1
        else:
            assert stat.S_ISREG(actual.st_mode) and actual.st_size == entry.file_size, path
            assert actual.st_mode & 0o7111 == mode & 0o111, path
            with z.open(entry) as src, path.open("rb") as installed:
                assert hashlib.file_digest(src, "sha256").digest() == hashlib.file_digest(
                    installed, "sha256").digest(), path
            files += 1
actual = set(dest.rglob("*"))
assert expected == actual, expected ^ actual
print(f"Matched {len(actual)} paths including {files} regular files and {links} links", flush=True)
reported = subprocess.check_output([dest / "bin/elide", "--version"], text=True).strip()
print("Installed Elide", reported)
assert reported.split("+")[0] == version
