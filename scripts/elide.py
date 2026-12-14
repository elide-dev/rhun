"""Verify Elide's build and publication before emitting any installer inputs."""
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import zipfile

VERSION = "1.7.0-rc.1"
COMMIT = "6468be89747f7fe7119425296497d012a8ae4837"
REPO = "elide-dev/runtime"
REPO_ID, OWNER_ID = "1093858318", "101684957"
ISSUER = "https://token.actions.githubusercontent.com"
WORKFLOW = f"https://github.com/{REPO}/.github/workflows/job."
BUILD = WORKFLOW + "build-dist.yml@refs/heads/main"
PUBLISH = WORKFLOW + "publish-release.yml@refs/heads/main"
SLSA = "https://slsa.dev/provenance/v1"
BASE = f"https://github.com/elide-dev/elide/releases/download/v{VERSION}/"
CACHE = Path("build/assets") / VERSION


def fetch(name):
    path = CACHE / name
    if not path.exists():
        tmp = path.with_suffix(path.suffix + ".part")
        subprocess.run(["curl", "-q", "--proto", "=https", "-fsSL", "--retry", "2",
                        "-o", tmp, BASE + name], check=True)
        tmp.replace(path)
    return path


def key(bundle):
    """Extract DER SubjectPublicKeyInfo only after the upstream verifier succeeds."""
    der = base64.b64decode(bundle["verificationMaterial"]["certificate"]["rawBytes"],
                           validate=True)
    pem = subprocess.check_output(["openssl", "x509", "-inform", "DER", "-pubkey",
                                   "-noout"], input=der)
    pub = subprocess.check_output(["openssl", "pkey", "-pubin", "-outform", "DER"],
                                  input=pem)
    return base64.b64encode(pub).decode()


def publication(record, name, digest):
    result = record["verificationResult"]
    cert = result["signature"]["certificate"]
    required = {
        "issuer": ISSUER, "subjectAlternativeName": PUBLISH,
        "sourceRepositoryIdentifier": REPO_ID, "sourceRepositoryOwnerIdentifier": OWNER_ID,
        "runnerEnvironment": "github-hosted", "sourceRepositoryDigest": COMMIT,
        "sourceRepositoryRef": "refs/heads/main", "sourceRepositoryURI": f"https://github.com/{REPO}",
        "buildSignerDigest": COMMIT, "buildSignerURI": PUBLISH,
        "buildConfigDigest": COMMIT, "buildTrigger": "workflow_dispatch",
    }
    timestamped = any(ts.get("type") == "TimestampAuthority"
                      and ts.get("uri") == "timestamp.githubapp.com"
                      for ts in result["verifiedTimestamps"])
    if not timestamped or any(cert.get(k) != v for k, v in required.items()):
        raise ValueError("unexpected publisher identity, commit or timestamp")
    bundle = record["attestation"]["bundle"]
    envelope = bundle["dsseEnvelope"]
    statement = result["statement"]
    payload = base64.b64decode(envelope["payload"], validate=True)
    original = json.loads(payload)
    if (envelope["payloadType"] != "application/vnd.in-toto+json"
            or statement["_type"] != "https://in-toto.io/Statement/v1"
            or statement["predicateType"] != SLSA
            or statement["predicate"]["runDetails"]["builder"]["id"] != PUBLISH
            or original != statement
            or payload != json.dumps(original, separators=(",", ":")).encode()):
        raise ValueError("unexpected or noncanonical SLSA statement")
    subjects = [s["digest"] for s in statement["subject"] if s["name"] == name]
    if subjects != [{"sha256": digest}]:
        raise ValueError(f"missing, duplicate or mismatched signed subject {name}")
    signature, = envelope["signatures"]
    return (key(bundle), signature["sig"], envelope["payload"])


def verify(name):
    path = fetch(name)
    bundle = fetch(name + ".bundle")
    subprocess.run(["cosign", "verify-blob", "--bundle", bundle,
                    "--certificate-identity", BUILD, "--certificate-github-workflow-sha", COMMIT,
                    "--certificate-github-workflow-ref", "refs/heads/main",
                    "--certificate-github-workflow-repository", REPO,
                    "--certificate-github-workflow-trigger", "workflow_dispatch",
                    "--use-signed-timestamps",
                    "--certificate-oidc-issuer", ISSUER, path], check=True, stdout=sys.stderr)
    results = json.loads(subprocess.check_output([
        "gh", "attestation", "verify", path, "--repo", REPO, "--format", "json",
        "--cert-identity", PUBLISH, "--cert-oidc-issuer", ISSUER, "--deny-self-hosted-runners",
        "--source-ref", "refs/heads/main", "--source-digest", COMMIT,
        "--signer-digest", COMMIT, "--predicate-type", SLSA]))
    with path.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    signed = json.loads(bundle.read_bytes())
    message = signed["messageSignature"]
    expected = {"algorithm": "SHA2_256", "digest": base64.b64encode(bytes.fromhex(digest)).decode()}
    if (message["messageDigest"] != expected
            or not any(t.get("inclusionProof") for t in signed["verificationMaterial"]["tlogEntries"])):
        raise ValueError(f"bad Sigstore digest or missing inclusion proof for {name}")
    # Require one unambiguous publication, shared by all selected distributions.
    record, = results
    return path, digest, publication(record, name, digest), (key(signed), message["signature"])


def inventory(path):
    if path.suffix == ".zip":
        with zipfile.ZipFile(path) as z:
            entries = [(e.filename, e.file_size) for e in z.infolist()]
    else:
        with tarfile.open(path) as tar:
            entries = [(e.name.removeprefix("./"), len(e.linkname.encode()) if e.issym() else e.size)
                       for e in tar if e.name != "."]
    roots = sorted({name.partition("/")[0] for name, _ in entries})
    if not roots or not all(re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]*", s) for s in roots):
        raise ValueError(f"unsupported top-level paths in {path}")
    return f"contents {len(entries)} {sum(size for _, size in entries)} {','.join(roots)}"


def distributions():
    for target in ("macos-arm64", "linux-amd64", "linux-arm64", "windows-amd64",
                   "linux-amd64-musl"):
        os, arch, *variant = target.split("-")
        libc = " musl" if variant else " glibc>=2.17" if target == "linux-amd64" else ""
        for component in ("", "python"):
            if component and variant:
                continue
            for fmt in (("zip",) if os == "windows" else ("zip", "tgz", "txz")):
                prefix = f"component {component} " if component else ""
                name = f"elide.{component + '.' if component else ''}{target}.{fmt}"
                yield f"{prefix}{os} {arch} base default{libc} {fmt}", name


def descriptor():
    CACHE.mkdir(parents=True, exist_ok=True)
    lines = [
        f"Elide {VERSION} 39 aurora #A58AFF #28BBFF #4EEBCD",
        "destination xdg elide ELIDE_HOME",
        "manifest .elide-manifest",
        "launcher elide",
        "interactive on",
        "question method How would you like to install Elide?",
        "question path Add Elide to your user PATH?",
        "question cleanup Archive a previous Elide installation?",
        "question confirm Install Elide with these settings?",
    ]
    evidence, publisher = [], None
    for row, name in distributions():
        path, digest, proof, build = verify(name)
        if publisher is not None and proof != publisher:
            raise ValueError("all distributions must share a publication statement")
        publisher = proof
        evidence.extend(build)
        lines.append(f"{row} {path.stat().st_size} {digest} {BASE}{name}")
        lines.append(inventory(path))
    lines.append(" ".join(["@github-v1", REPO, COMMIT, *publisher, *evidence]))
    return "\n".join(lines)


if __name__ == "__main__":
    print(descriptor())
