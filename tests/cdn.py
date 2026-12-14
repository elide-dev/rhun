"""Assemble a complete release and drive the generated shell from a pipe."""
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from test import BUILDER, run

source = Path("examples/elide.rhun")
base = "https://downloads.example.org/"
prefix = "products/elide/1.7.0-rc.1"
with TemporaryDirectory() as temp:
    work = Path(temp)
    release, setup, output = work / "release", work / "installer", work / "cdn"
    run(BUILDER, "--cdn", base, prefix, source, release)
    before = source.read_text().splitlines()
    after = release.read_text().splitlines()
    expected = [line.split()[-1] for line in before if " https://github.com/" in line]
    assert [line.split()[1] for line in after if line.startswith("github ")] == expected
    after = [line for line in after if not line.startswith("github ")]
    assert len(before) == len(after)
    for old, new in zip(before, after):
        if " https://" in old:
            name = old.rsplit("/", 1)[-1]
            assert new == old.rsplit(" ", 1)[0] + f" {base}{prefix}/assets/{name}"
        else:
            assert new == old
    run(BUILDER, release, setup)
    for extra, url_prefix in (([], f"{base}{prefix}/assets/"), (["--github"], "https://github.com/")):
        result = json.loads(run(setup, "--plan", "--json", "--with-python", "--no-banner", *extra))
        assert result["url"].startswith(url_prefix)
        assert result["components"][0]["url"].startswith(url_prefix)
        assert result["attested"]
    rewritten = work / "second"
    run(BUILDER, "--cdn", base, "second", release, rewritten)
    assert rewritten.read_text().count("\ngithub ") == len(expected)
    run(BUILDER, "--bootstrap", base, prefix, setup, output)
    run(BUILDER, "--bootstrap", base, prefix, setup, output, ok=False)
    assert {p.name for p in output.iterdir()} == {"installer.exe", "install.sh", "install.ps1"}
    binary = (output / "installer.exe").read_bytes()
    assert binary == setup.read_bytes()
    digest = hashlib.sha256(binary).hexdigest()
    for name in ("install.sh", "install.ps1"):
        text = (output / name).read_text()
        assert f"{base}{prefix}/installer.exe" in text and digest in text
        assert "rhun" not in text.lower()
    # Keep the installer and checksum real. Replace only the download command.
    curl = work / "curl"
    curl.write_text('#!/bin/sh\nwhile [ "$1" != --output ]; do shift; done\ncp "$HOME/cdn/installer.exe" "$2"\n')
    curl.chmod(0o700)
    scratch = work / "scratch"
    scratch.mkdir()
    def piped():
        return subprocess.run(["sh", "-s", "--", "--dry-run", "--json"],
                              input=(output / "install.sh").read_bytes(), capture_output=True,
                              env=dict(PATH=f"{work}:/bin:/usr/bin", HOME=temp, TMPDIR=str(scratch)))
    good = piped()
    assert not good.returncode, good.stderr
    assert json.loads(good.stdout)["url"].startswith(f"{base}{prefix}/assets/")
    assert not list(scratch.iterdir())
    (output / "installer.exe").write_bytes(binary+b"bad")
    bad = piped()
    assert bad.returncode and b"SHA-256 mismatch" in bad.stderr and not bad.stdout
    assert not list(scratch.iterdir())
    run(BUILDER, "--bootstrap", base, prefix, output / "installer.exe", work / "bad", ok=False)
    for domain, path in (("http://example.org", "-"), (base, "a/../b"), (base, "x'y"),
                         (base, "$(pwd)"), ("https://user:pass@example.org", "-"),
                         ("https://invalid:99999", "-"), (base, "a?b=c")):
        run(BUILDER, "--bootstrap", domain, path, setup, work / "bad", ok=False)
    assert not (work / "bad").exists()
    run(BUILDER, "--bootstrap", base, "-", setup, work / "flat")
    assert f"{base}installer.exe" in (work / "flat/install.sh").read_text()
print("CDN rewrite, launch scripts, piped plan, cleanup and tamper checks passed")
