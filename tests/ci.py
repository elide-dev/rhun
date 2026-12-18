"""Offline native smoke test for standalone Rhun artifacts."""
import argparse
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import zipfile

from native_descriptor import signing_key
from standalone import loader_path


def smoke(root, builder, installer):
    system = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
    # Cosmo's PE slice is x86-64, including when emulated on Windows on Arm.
    arch = "amd64" if system == "windows" else {
        "arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64", "amd64": "amd64",
    }[platform.machine().lower()]
    target = f"{system}-{arch}"
    if "EXPECTED_TARGET" in os.environ:
        assert target == os.environ["EXPECTED_TARGET"], target
        for binary in (builder, installer):
            digest = hashlib.sha256(binary.read_bytes()).hexdigest()
            manifest = (builder.parent / "SHA256SUMS").read_text().splitlines()
            assert f"{digest}  {binary.name}" in manifest
            if binary == builder:
                assert digest == os.environ["EXPECTED_BUILDER"]
    home, scratch = root / "home", root / "tmp"
    home.mkdir()
    scratch.mkdir()
    env = dict(os.environ, PATH=loader_path(root),
               HOME=str(home), USERPROFILE=str(home), TMPDIR=str(scratch),
               TMP=str(scratch), TEMP=str(scratch), CI="true", DO_NOT_TRACK="1")

    def run(exe, *args, error=None):
        cmd = ([] if os.name == "nt" else ["/bin/sh"]) + [exe, *args]
        p = subprocess.run(cmd, cwd=root, env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, encoding="utf-8", timeout=90)
        if error is None:
            assert p.returncode == 0, (cmd, p.returncode, p.stdout, p.stderr)
        else:
            assert p.returncode != 0 and error in p.stderr, (cmd, p.returncode, p.stderr)
        assert not list(home.iterdir()), list(home.iterdir())
        assert not list(scratch.iterdir()), list(scratch.iterdir())
        return p.stdout

    # Artifact transports can drop POSIX mode bits. Only touch private copies.
    for src, dst in ((builder, "rhun.exe"), (installer, "elide-install.exe")):
        shutil.copyfile(src, root / dst)
        if os.name != "nt":
            (root / dst).chmod(0o700)
    tool, elide = root / "rhun.exe", root / "elide-install.exe"
    assert "--prepare" in run(tool, "--help")
    assert "--plan" in run(elide, "--help")
    with zipfile.ZipFile(elide) as image:
        descriptor = image.read("elide.run").split(b"\n", 1)[1]
    version = descriptor.splitlines()[0].split()[1].decode()
    assert run(elide, "--version").strip() == f"Elide {version}"

    # The example ships macOS arm64 only. The portable builder must also work
    # on an Intel Mac even if this particular release has no payload for it.
    if target == "macos-amd64" and b"\nmacos amd64 base default " not in descriptor:
        run(elide, "--plan", "--json", error="unsupported host or variant")
    else:
        plan = json.loads(run(elide, "--plan", "--json", "--jobs=8", "--mbps=10", "--prefix", "Elide preview"))
        assert (plan["os"], plan["arch"], plan["variant"]) == (system, arch, "default"), plan
        fmt = "zip" if system == "windows" else "txz"
        assert plan["url"].endswith(f"/elide.{target}.{fmt}"), plan
        assert plan["name"] == "Elide" and plan["version"] == version and plan["attested"]
        assert plan["inventory"]["entries"] > 0 and "bin" in plan["inventory"]["roots"]
        assert plan["destination"] == "Elide preview" and not (root / "Elide preview").exists()
        assert plan["add_path"] == (system != "windows")
        assert not plan["register"] and plan["telemetry"] is None

    # Reproduce the shared development installer from its embedded descriptor.
    (root / "elide.rhun").write_bytes(descriptor)
    run(tool, "elide.rhun", "rebuilt.exe")
    assert (root / "rebuilt.exe").read_bytes() == elide.read_bytes()

    files = {"bin/hello.txt": b"hello\n" * 4096, "README.txt": b"native smoke test\n"}
    expanded = sum(map(len, files.values()))

    if system == "windows":
        win = sys.getwindowsversion()
        current = f"{win.major}.{win.minor}.{win.build}"
        newer = f"{win.major}.{win.minor}.{win.build + 1}"

    def release(path, fmt, payload):
        digest = hashlib.sha256(payload).hexdigest()
        requirement = f"windows>={current} " if system == "windows" and fmt == "zip" else ""
        path.write_bytes((
            "Smoke 1.0 39\n"
            f"{system} {arch} base default {requirement}{fmt} {len(payload)} {digest} https://example.invalid/app.{fmt}\n"
            f"contents {len(files)} {expanded} bin,README.txt\n"
        ).encode())
        return digest

    def check_tree(before, dest):
        for name, data in files.items():
            assert (dest / name).read_bytes() == data
        expected = before | {dest, dest / "bin"} | {dest / name for name in files}
        assert set(root.rglob("*")) == expected, set(root.rglob("*")) ^ expected

    archive = root / "local package.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for path, data in files.items():
            z.writestr(path, data)
    payload = archive.read_bytes()
    digest = release(root / "release.rhun", "zip", payload)
    app = root / "setup.exe"
    run(tool, "release.rhun", app.name)
    dest = root / "installed app"
    options = ["--archive", archive.name, "--prefix", dest.name, "--jobs", "2"]
    before = set(root.rglob("*"))
    plan = json.loads(run(app, "--plan", "--json", *options))
    assert plan["sha256"] == digest and plan["bytes"] == len(payload)
    assert plan["inventory"]["expanded_bytes"] == expanded
    if system == "windows":
        assert plan["windows_minimum"] == current and plan["libc"] is None
        assert f"Minimum Windows: {current}" in run(app, "--plan", *options)
    assert run(app, "--list-files", *options).splitlines() == [
        f"file\t{len(data)}\t{name}" for name, data in files.items()]
    assert set(root.rglob("*")) == before

    archive.write_bytes(bytes([payload[0] ^ 1]) + payload[1:])
    run(app, *options, error="SHA-256 mismatch")
    assert set(root.rglob("*")) == before
    archive.write_bytes(payload)
    run(app, *options)
    run(app, *options, error="destination must be new")
    with app.open("ab") as modified:
        modified.write(b"unexpected trailing bytes")
    run(app, "--plan", "--json", error="installer integrity check failed")
    check_tree(before, dest)

    if system == "windows":
        source = (root / "release.rhun").read_text()
        (root / "future.rhun").write_text(source.replace(f"windows>={current}", f"windows>={newer}"))
        future = root / "future.exe"
        run(tool, "future.rhun", future.name)
        label = "Windows Server" if win.product_type in (2, 3) else "Windows"
        reason = f"requires Windows {newer} or newer (found {label} {current})"
        rejected = root / "unsupported"
        for args in (["--plan", "--json"], ["--archive", archive.name]):
            assert not run(future, *args, "--prefix", rejected.name, error=reason)
            assert not rejected.exists()

    # Exercise the separate signed stage and the XZ reader. Only the test
    # harness uses host GnuPG, outside the builder and installer environment.
    txz = root / "package.txz"
    with tarfile.open(txz, "w:xz") as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, BytesIO(data))
    release(root / "signed.rhun", "txz", txz.read_bytes())
    signed = root / "signed.exe"
    prepared = root / "elide.run"
    with signing_key(root) as (key, sign):
        run(tool, "--prepare", key, "signed.rhun", prepared)
        run(tool, "--seal", key, prepared, sign(prepared), signed)
        run(tool, "--verify", key, signed)
    assert json.loads(run(signed, "--plan", "--json"))["signed"]
    before = set(root.rglob("*"))
    dest = root / "signed app"
    run(signed, "--archive", txz.name, "--prefix", dest.name)
    check_tree(before, dest)
    print(f"{target} passed standalone Elide {version}, reproducible packaging, "
          "ZIP and signed TXZ installs and tamper checks")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("builder", type=Path)
    parser.add_argument("installer", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory() as tmp:
        smoke(Path(tmp).resolve(), args.builder, args.installer)
