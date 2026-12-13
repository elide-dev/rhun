"""Convert a verified Release Please draft into one two-part Rhun release."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory


# The default build-infra asset signing subkey, separate from the tag key.
SIGNER = "82F3BA0161EDF78363D1536221359F95B8A56EE3"
WORKFLOW = ("https://github.com/elide-dev/build-infra/.github/workflows/"
            "sign-release-assets.yml@b92090c2407487ab5571c1bf8a6e4993fa4efb12")
ASSETS = {"rhun.exe", "release.json", "SHA256SUMS"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def short_version(version):
    require(re.fullmatch(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.0", version),
            "Release Please must select a major.minor.0 version")
    return version[:-2]


def check_tag(tag, version, sha):
    require(tag.get("tag") == f"release-please-{version}" and
            tag.get("tagger", {}).get("email") == "elidebot@elide.dev" and
            tag.get("object", {}).get("type") == "commit" and
            tag.get("object", {}).get("sha") == sha and
            tag.get("verification", {}).get("verified") is True and
            tag.get("verification", {}).get("reason") == "valid",
            "Expected the verified build-infra tag on this tested commit")


def digest_of(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def stage(source, out, version, sha, digest):
    short = short_version(version)
    require(re.fullmatch("[0-9a-f]{40}", sha), "Invalid Git commit")
    require(digest_of(source / "rhun.exe") == digest, "Builder digest mismatch")
    out.mkdir()
    shutil.copyfile(source / "rhun.exe", out / "rhun.exe")
    # Bind the two-part name to the exact commit and binary under both signatures.
    metadata = {"version": short, "commit": sha, "sha256": digest}
    (out / "release.json").write_text(json.dumps(metadata, indent=2) + "\n")
    (out / "SHA256SUMS").write_text("".join(
        f"{digest_of(out / name)}  {name}\n" for name in ("rhun.exe", "release.json")))


def api(endpoint, *args):
    return json.loads(subprocess.check_output(
        ["gh", "api", f"repos/{os.environ['GITHUB_REPOSITORY']}/{endpoint}", *args]))


def verify_signatures(assets, signed, sha):
    with TemporaryDirectory() as home:
        gpg = ["gpg", "--batch", "--no-options", "--homedir", home]
        key = signed / "release-key.asc"
        subprocess.run([*gpg, "--import", key], check=True)
        for name in sorted(ASSETS):
            signature = signed / "signatures" / (name + ".asc")
            result = subprocess.check_output(
                [*gpg, "--status-fd=1", "--verify", signature, assets / name], text=True)
            require(f"[GNUPG:] VALIDSIG {SIGNER} " in result, "Unexpected asset signer")
            bundle = signed / "signatures" / (name + ".sigstore.json")
            subprocess.run([
                "cosign", "verify-blob", assets / name, "--bundle", bundle,
                "--certificate-identity", WORKFLOW,
                "--certificate-oidc-issuer", "https://token.actions.githubusercontent.com",
                "--certificate-github-workflow-repository", os.environ["GITHUB_REPOSITORY"],
                "--certificate-github-workflow-sha", sha,
            ], check=True)
            shutil.copyfile(bundle, assets / bundle.name)
            shutil.copyfile(signature, assets / signature.name)
        shutil.copyfile(key, assets / key.name)


def publish(assets, version, sha, digest):
    short = short_version(version)
    tag = f"release-please-{version}"
    require({p.name for p in assets.iterdir()} == ASSETS, "Unexpected release inputs")
    require(digest_of(assets / "rhun.exe") == digest, "Untested builder")
    require(json.loads((assets / "release.json").read_text()) ==
            {"version": short, "commit": sha, "sha256": digest}, "Release manifest mismatch")
    subprocess.run(["sha256sum", "--strict", "--check", "SHA256SUMS"], cwd=assets, check=True)
    verify_signatures(assets, Path("signed"), sha)
    drafts = [r for r in api("releases?per_page=100") if r["tag_name"] == tag and r["draft"]]
    require(len(drafts) == 1, "Expected a single unpublished Release Please draft")
    draft = drafts[0]
    existing = {item["name"]: item["digest"] for item in draft["assets"]}
    expected = {p.name: "sha256:" + digest_of(p) for p in assets.iterdir()}
    require(existing.items() <= expected.items(), "Unexpected or modified draft assets")
    missing = sorted(expected.keys() - existing.keys())
    if missing:
        subprocess.run(["gh", "release", "upload", tag, *(assets / f for f in missing)], check=True)
    endpoint = f"releases/{draft['id']}"
    ready = api(endpoint)
    require(ready["draft"] and ready["tag_name"] == tag and
            {a["name"]: a["digest"] for a in ready["assets"]} == expected,
            "Uploaded assets differ from verified files")
    # GitHub creates the short ref at target_commitish when publishing the draft.
    refs = api(f"git/matching-refs/tags/{short}")
    require(all(ref["ref"] != f"refs/tags/{short}" for ref in refs), "Release tag already exists")
    notes = (draft.get("body") or "").replace(tag, short).replace(version, short)
    result = api(endpoint, "-X", "PATCH", "-f", f"tag_name={short}", "-f", f"name={short}",
                 "-f", f"target_commitish={sha}", "-f", f"body={notes}", "-F", "draft=false")
    require(result["tag_name"] == short and not result["draft"] and
            api(f"git/ref/tags/{short}")["object"]["sha"] == sha, "Unexpected published release")
    print(result["html_url"])


def main():
    sha = os.environ["GITHUB_SHA"]
    digest = os.environ["BUILDER_SHA256"]
    version = Path(".github/release-version").read_text().strip()
    short = short_version(version)
    require(json.loads(Path(".release-please-manifest.json").read_text())["."] == version,
            "Release version files disagree")
    tag = f"release-please-{version}"
    if os.environ.get("RESUME"):
        require(os.environ["RESUME"] == short, "Only the current draft can resume")
    else:
        require(os.environ["RELEASE_TAG"] == tag and os.environ["RELEASE_SHA"] == sha,
                "Only release the commit tested in this run")
    ref = api(f"git/ref/tags/{tag}")["object"]
    require(ref["type"] == "tag", "An annotated tag is required")
    check_tag(api("git/tags/" + ref["sha"]), version, sha)
    if sys.argv[1:] == ["stage"]:
        stage(Path("build"), Path("qualified"), version, sha, digest)
    elif sys.argv[1:] == ["publish"]:
        publish(Path("qualified"), version, sha, digest)
    else:
        raise SystemExit("Expected stage or publish")


if __name__ == "__main__":
    main()
