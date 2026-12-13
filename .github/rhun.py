"""Run only the supplied builder. Signing remains a separate workflow step."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory


def path(name, default=""):
    raw = os.environ.get("RHUN_" + name) or default
    if not raw:
        raise ValueError("missing " + name.lower().replace("_", "-"))
    value = Path(raw).absolute()
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in str(value)):
        raise ValueError("unexpected control character in path")
    return value


def digest(source):
    sha = hashlib.sha256()
    with source.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            sha.update(block)
    return sha.hexdigest()


def build(tmp):
    mode = os.environ["RHUN_MODE"]
    if mode not in ("build", "prepare", "seal", "verify"):
        raise ValueError("choose build, prepare, seal or verify")
    if mode != "seal" and os.environ.get("RHUN_SIGNATURE"):
        raise ValueError("signature is only valid for seal")
    if mode == "build" and os.environ.get("RHUN_PUBLIC_KEY"):
        raise ValueError("build is unsigned, use prepare or seal with a public key")
    if mode == "verify" and os.environ.get("RHUN_OUTPUT"):
        raise ValueError("verify takes a source and no output filename")

    # GitHub artifact downloads can lose the executable bit. Hash the actual
    # private copy we run and keep the APE loader cache in the same directory.
    builder = Path(tmp) / "rhun.exe"
    shutil.copyfile(path("BUILDER", "build/rhun.exe"), builder)
    builder.chmod(0o700)
    expected = os.environ.get("RHUN_EXPECTED")
    if expected and digest(builder) != expected.lower():
        raise ValueError("builder SHA-256 mismatch")
    command = [builder] if os.name == "nt" else ["/bin/sh", builder]
    source = path("SOURCE")
    output = source if mode == "verify" else path(
        "OUTPUT", "elide.run" if mode == "prepare" else "installer.exe")
    if mode == "build":
        args = [source, output]
    else:
        key = path("PUBLIC_KEY")
        args = ["--" + mode, key, source]
        if mode == "seal":
            args.append(path("SIGNATURE"))
        if mode != "verify":
            args.append(output)
    if mode != "verify":
        output.parent.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, TMPDIR=tmp)
    if os.name != "nt":
        env["PATH"] = os.defpath
        env["HOME"] = tmp
    subprocess.run([*command, *args], env=env, check=True)
    if mode == "seal":
        subprocess.run([*command, "--verify", key, output], env=env, check=True)
    result = digest(output)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as stream:
        print(f"path={output}", file=stream)
        print(f"sha256={result}", file=stream)


if __name__ == "__main__":
    try:
        with TemporaryDirectory() as tmp:
            build(tmp)
    except subprocess.CalledProcessError as error:
        sys.exit(error.returncode)
    except (ValueError, OSError) as error:
        sys.exit(f"rhun: {error}")
