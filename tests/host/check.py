"""Exercise the sanitized release verifier, renderer and parallel ZIP workers."""
import base64
import hashlib
from io import BytesIO
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import zipfile
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from native_descriptor import signing_key


def run(data, *args, error=None):
    p = subprocess.run(["build/host/check", *args], input=data, timeout=30,
                       capture_output=True)
    # Expected input rejections must never absorb a sanitizer failure.
    stderr = p.stderr.decode(errors="replace")
    if ("Sanitizer" in stderr or "runtime error:" in stderr or
            p.returncode != int(error is not None) or (error and error not in stderr)):
        raise AssertionError((args, p.returncode, stderr))
    return p.stdout


def signed_roundtrip(root):
    source = Path("examples/elide.rhun").read_bytes()
    # Independently reconstruct the signature input for the empty ZIP stage.
    digest = hashlib.sha256(b"PK\x05\x06" + bytes(18)).hexdigest()
    descriptor = root / "elide.run"
    header = f"# rhun-v1 stage-sha256={digest}\n".encode()
    descriptor.write_bytes(header + source)
    with signing_key(root) as (key, sign):
        sig = sign(descriptor)
        image = run(source, "package", key, sig)
        with zipfile.ZipFile(BytesIO(image)) as archive:
            assert archive.testzip() is None
            assert archive.read("elide.run") == descriptor.read_bytes()
            assert archive.read("elide.run.sig") == sig.read_bytes()
        assert run(image, "inspect", key).split() == source.split()[:2]
        for offset, error in [(0, "integrity"), (image.index(source), "OpenPGP"),
                              (image.index(sig.read_bytes()) + sig.stat().st_size - 1, "OpenPGP"),
                              (image.rindex(b"elide.run.sig"), "integrity")]:
            changed = bytearray(image)
            changed[offset] ^= 1
            run(changed, "inspect", key, error=error)
        run(image[:-1], "inspect", key, error="integrity")
        run(image + b"extra", "inspect", key, error="integrity")
        # Truncated packets, malformed hashed regions and noncanonical MPIs
        # must fail before any variable-width field is dereferenced.
        broken = root / "broken"
        signing_key_bytes = key.read_bytes()
        for length in (1, 11, 16, int.from_bytes(signing_key_bytes[1:3], "big") + 2):
            broken.write_bytes(signing_key_bytes[:length])
            run(source, "package", broken, sig, error="OpenPGP")
        packet = sig.read_bytes()
        tail = 9 + int.from_bytes(packet[7:9], "big")
        for offset, replacement in ((7, b"\xff\xff"), (9, b"\0"), (9, b"\xbf"),
                                    (tail + 14, b"\0\0"), (tail + 14, b"\xff\xff")):
            broken.write_bytes(packet[:offset] + replacement + packet[offset + len(replacement):])
            run(source, "package", key, broken, error="OpenPGP")
        # Supply a fresh valid descriptor signature over a damaged upstream proof.
        modified = source.replace(b"@github-v1 ", b"@github-v1 other/", 1)
        descriptor.write_bytes(header + modified)
        run(modified, "package", key, sign(descriptor), error="provenance")
        # A second spelling of the same pinned key is not canonical base64.
        spki = source.split(b"@github-v1 ", 1)[1].split()[2]
        assert spki.endswith(b"==")
        alternate = spki[:-3] + bytes([spki[-3] + 1]) + b"=="
        assert base64.b64decode(alternate) == base64.b64decode(spki)
        modified = source.replace(spki, alternate, 1)
        descriptor.write_bytes(header + modified)
        run(modified, "package", key, sign(descriptor), error="provenance")

        # Exercise both independent proofs under the sanitizers. A fresh
        # OpenPGP signature must never authorize malformed timestamp DER.
        bundle = json.loads(Path("tests/fixtures/elide-v1.7.0-rc.1.release.json").read_bytes())
        timestamp = bundle["verificationMaterial"]["timestampVerificationData"]["rfc3161Timestamps"][0]
        token = base64.b64decode(timestamp["signedTimestamp"])
        for data in (token, token[:-1], b"\x30\x82\xff\xff", token + b"\x00"):
            timestamp["signedTimestamp"] = base64.b64encode(data).decode()
            encoded = base64.b64encode(zlib.compress(json.dumps(bundle).encode()))
            proof = b"@github-release-v1 elide-dev/elide v1.7.0-rc.1 zlib:" + encoded + b"\n"
            modified = source.replace(b"@github-v1 ", proof + b"@github-v1 ", 1)
            descriptor.write_bytes(header + modified)
            run(modified, "package", key, sign(descriptor),
                error=None if data == token else "invalid GitHub release attestation")


def extraction(root):
    descriptor = root / "zip.rhun"
    first, second = root / "first", root / "second"
    files = {f"bin/tool{i}": bytes([i]) * (65536 + i) for i in range(12)}
    files["share/data/readme"] = b"stored"
    target = "../share/data/readme"
    total = sum(map(len, files.values())) + len(target)
    stream = BytesIO()
    with zipfile.ZipFile(stream, "w") as z:
        for name, content in files.items():
            z.writestr(name, content, zipfile.ZIP_DEFLATED if name.startswith("bin/")
                       else zipfile.ZIP_STORED)
        link = zipfile.ZipInfo("bin/readme")
        link.external_attr = 0o120777 << 16
        z.writestr(link, target)
    data = stream.getvalue()

    def extract(payload, a, b, size=total, error="archive rejected"):
        descriptor.write_text(
            f"Test 1 39\nlinux amd64 base default zip {len(payload)} "
            f"{hashlib.sha256(payload).hexdigest()} https://example.invalid/test.zip\n"
            f"contents {len(files)+1} {size} bin,share\n")
        run(payload, "extract", descriptor, a, b, error=error)

    extract(data, first, second, error=None)
    for dest in (first, second):
        assert (dest / "bin/readme").is_symlink()
        assert (dest / "bin/readme").read_bytes() == b"stored"
        for name, content in files.items():
            assert (dest / name).read_bytes() == content
    bad = root / "bad"
    extract(data[:-1], bad, bad)
    extract(data, bad, bad, size=total + 1)
    extract(data.replace(b"bin/tool0", b"../escape"), bad, bad)
    extract(data.replace(b"bin/tool0", b"aux/tool0"), bad, bad)
    assert not bad.exists() and not (root / "escape").exists()
    # Corrupt a central CRC to force failure inside an extraction worker.
    damaged = bytearray(data)
    damaged[damaged.index(b"PK\x01\x02") + 16] ^= 1
    extract(damaged, bad, bad)
    assert bad.exists()


with TemporaryDirectory() as directory:
    signed_roundtrip(Path(directory))
    extraction(Path(directory))
print("Sanitized signature, provenance, display and ZIP checks passed")
