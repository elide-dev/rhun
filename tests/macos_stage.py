"""Build signed fixtures on any host. Run the native installer on macOS."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import zipfile

from native_descriptor import signing_key
from test import ARCH, BUILDER, OS, run

BUNDLE = "dev.example.installer"
BRAND = b"Fixture 2.1 39"
LOCAL = ["--id", BUNDLE, "--ad-hoc"]


def execute(*args, error=None, env=None):
    p = subprocess.run(args, env=env, capture_output=True, text=True,
                       stdin=subprocess.DEVNULL, timeout=30)
    if error is None:
        assert not p.returncode, p
    else:
        assert p.returncode and error in p.stderr, p
    return p.stdout


def exercise(root):
    tool = root / "rhun.exe"
    shutil.copyfile(os.getenv("NATIVE_BUILDER", BUILDER), tool)
    tool.chmod(0o700)
    archive = root / "fixture.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("bin/example", b"hello")
        z.writestr("share/example/readme", b"world")
        link = zipfile.ZipInfo("bin/alias")
        link.create_system = 3
        link.external_attr = 0o120777 << 16
        z.writestr(link, "example")
    data = archive.read_bytes()
    sha = hashlib.sha256(data).hexdigest()
    origin = "https://example.invalid"
    package = f"{len(data)} {sha} {origin}/example"
    source, descriptor, installer = (root / n for n in ("release", "elide.run", "setup.exe"))
    with signing_key(root) as (key, sign):
        def seal(platform):
            text = BRAND.decode() + "\n"
            requirement = "macos>=12.0 " if platform == "macos" else ""
            for arch in ("amd64", "arm64"):
                text += f"{platform} {arch} base default {requirement}zip {package}.zip\n"
                if platform == "macos":
                    text += (f"macos {arch} base future macos>=99.0 zip {package}.zip\n"
                             f"macos {arch} base graphical macos>=12.0 pkg {package}.pkg\n"
                             "publisher team A123456789\n")
            source.write_bytes(text.encode())
            run(tool, "--prepare", key, source, descriptor)
            run(tool, "--seal", key, descriptor, sign(descriptor), installer)

        def convert(output, *options, ok=True):
            return run(tool, "--macos", key, installer, output, *options, ok=ok)

        raw = root / "unsigned"
        seal("linux")
        assert "no macOS distribution" in convert(raw, "--unsigned", ok=False)
        assert not raw.exists()
        installer.unlink()
        descriptor.unlink()
        seal("macos")

    image = installer.read_bytes()
    for altered in (image[:-1], image.replace(BRAND, b"Fixture 2.0 39"), b"!" + image[1:]):
        installer.write_bytes(altered)
        convert(raw, "--unsigned", ok=False)
        assert not raw.exists()
    installer.write_bytes(image)
    convert(raw, "--unsigned")
    assert raw.read_bytes()[:4] == bytes.fromhex("cafebabe")
    assert raw.read_bytes().count(image) == 2
    convert(raw, "--unsigned", ok=False)
    assert raw.read_bytes().count(image) == 2
    cli = root / "Setup"
    convert(cli, "--id", BUNDLE, "--identity", "-", "--notary-profile", "-", ok=False)
    assert not cli.exists()
    if OS != "macos":
        assert "requires a Mac" in convert(cli, *LOCAL, ok=False)
        assert not cli.exists()
        return

    convert(cli, *LOCAL)
    assert set(execute("lipo", "-archs", cli).split()) == {"x86_64", "arm64"}
    for arch in ("arm64", "x86_64"):
        commands = execute("otool", "-arch", arch, "-l", cli)
        assert "minos 12.0" in commands, arch
    verify = ["codesign", "--verify", "--all-architectures", "--strict"]
    execute(*verify, cli)
    assert "--gui" in execute(cli, "--help")
    execute(cli, "--gui", "--plan", error="unknown option")
    execute(cli, "--require-sandbox", "--plan", error="cannot enforce")
    execute(cli, "--require-attestation", "--plan", error="provenance")
    plan = json.loads(execute(cli, "--plan", "--json"))
    assert plan["signed"] and plan["os"] == OS and plan["arch"] == ARCH and plan["sha256"] == sha
    assert plan["macos_minimum"] == "12.0" and plan["libc"] is None
    host = ".".join(execute("/usr/bin/sw_vers", "-productVersion").strip().split(".")[:2])
    failure = f"requires macOS 99.0 or newer (found macOS {host})"
    for command in ((cli,), ("/bin/sh", installer)):
        dest = root / "unsupported"
        execute(*command, "--future", "--plan", "--json", error=failure)
        execute(*command, "--future", "--archive", archive, "--prefix", dest, error=failure)
        assert not dest.exists()
        assert json.loads(execute(*command, "--plan", "--json"))["macos_minimum"] == "12.0"
    assert "bin/example" in execute(cli, "--archive", archive, "--list-files")
    execute(cli, "--archive", archive, "--verify-only")
    execute(cli, "--graphical", "--archive", archive, error="--allow-native")
    execute(cli, "--graphical", "--archive", archive, "--verify-only",
            error="native publisher verification failed")
    app = root / "Example & Tools.app"
    convert(app, *LOCAL)
    execute(*verify, app)
    bundled = app / "Contents/MacOS/Installer"
    assert json.loads(execute(bundled, "--plan", "--json")) == plan
    home = root / "home"
    home.mkdir(mode=0o700)
    dest = home / "My Tools"
    env = dict(os.environ, HOME=str(home), ZDOTDIR=str(home))
    execute(bundled, "--archive", archive, "--prefix", dest, "--add-path", "--shell", "zsh",
            env=env)
    assert (dest / "bin/alias").is_symlink() and (dest / "bin/alias").read_bytes() == b"hello"
    assert (dest / "share/example/readme").read_bytes() == b"world"
    assert str(dest / "bin") in (home / ".zshrc").read_text()
    assert set(home.iterdir()) == {dest, home / ".zshrc"}

    # A byte-only copy retains its Apple signature. Independently test the
    # inner signature after replacing a broken outer signature with an ad hoc one.
    transported = root / "copy"
    shutil.copyfile(cli, transported)
    transported.chmod(0o700)
    execute(*verify, transported)
    assert execute(transported, "--version").strip() == "Fixture 2.1"
    changed = root / "modified"
    original = cli.read_bytes()
    assert original.count(BRAND) == 2
    changed.write_bytes(original.replace(BRAND, b"Fixture 2.2 39"))
    changed.chmod(0o700)
    execute(*verify, changed, error="")
    execute("codesign", "--force", "--sign", "-", "--options", "runtime", changed)
    execute(*verify, changed)
    execute(changed, "--plan", error="OpenPGP")


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        exercise(Path(directory).resolve())
    print(f"Verified macOS packaging on {OS} {ARCH}")
