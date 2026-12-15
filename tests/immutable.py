"""Verify real immutable GitHub releases with no token, gh or network access.

Fixtures are the public Sigstore bundles returned by
gh release verify TAG --repo OWNER/REPO --format json --jq '.attestation.bundle'.
No fixture payload or signing key is trusted by the test installer.
"""
import base64
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile
import zlib

from native_descriptor import signing_key
from standalone import loader_path
from test import ARCH, BUILDER, OS

FIXTURES = Path(__file__).resolve().parent / "fixtures"
ELIDE = FIXTURES / "elide-v1.7.0-rc.1.release.json"
CDN_BUNDLE = FIXTURES / "elide-v1.6.4.release.json"
# The descriptor from https://dl.elide.dev/artifacts/release/1.6.4/installer/installer.exe
# (elide.run without its original stage hash). Sign it with this test's key.
CDN_DESC = (FIXTURES / "elide-v1.6.4.rhun").read_text()
MISE = FIXTURES / "mise-v2026.11.1.release.json"
REQUIRE = "--require-release-attestation"
BUNDLE = "--release-bundle"
MISMATCH = "selected archive does not match the GitHub release attestation"

# Fixture rows use the current test host so every native runner can exercise
# the same published subjects. The upstream binaries are never executed.
BASE = "elide.linux-amd64.zip"
PYTHON = "elide.python.linux-amd64.zip"
ZSTD = "mise-v2026.11.1-linux-x64.tar.zst"
SHA = "8fb85036d4c1871070e8392ff98a43caae0b0233158dacba6ac76409dc6f0d32"
PY_SHA = "3d02be75fb27e15b7ceb3bbeb205fc399becdc12573e0f41e0284f03def2c096"
ZSTD_SHA = "f03bdcce49d820f94711b6e25372a2c060e3b2ae305a0693460e555e8336d3e7"
URL = "https://github.com/elide-dev/elide/releases/download/v1.7.0-rc.1"
ZIP_ROW = f"{OS} {ARCH} base default zip 643900454 {SHA} {URL}/{BASE}\n"
PY_ROW = f"component python {OS} {ARCH} base default zip 494110147 {PY_SHA} {URL}/{PYTHON}\n"
ZIP_DESC = "Elide 1.7.0-rc.1 39\n" + ZIP_ROW + PY_ROW
ZSTD_DESC = (f"Mise 2026.11.1 39\n{OS} {ARCH} base default tzst 43081122 {ZSTD_SHA} "
             f"https://github.com/jdx/mise/releases/download/v2026.11.1/{ZSTD}\n")


def directive(bundle, compressed=True):
    raw = json.dumps(json.loads(bundle.read_bytes()), separators=(",", ":"))
    data = "zlib:" + base64.b64encode(zlib.compress(raw.encode(), 9)).decode() if compressed else raw
    origin = "elide-dev/elide v1.7.0-rc.1" if bundle == ELIDE else "jdx/mise v2026.11.1"
    return f"@github-release-v1 {origin} {data}\n"


class Immutable(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.desc = self.root / "input.rhun"
        self.app = self.root / "setup.exe"
        self.env = dict(PATH=loader_path(self.root), HOME=tmp.name, USERPROFILE=tmp.name,
                        TMPDIR=tmp.name, TEMP=tmp.name, TMP=tmp.name, CI="1")
        if os.name == "nt":
            self.env["SystemRoot"] = os.environ["SystemRoot"]

    def invoke(self, *args, binary=None, error=None):
        cmd = ([] if os.name == "nt" else ["sh"]) + [binary or self.app, *args]
        p = subprocess.run(cmd, env=self.env, cwd=self.root, capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=30, text=True)
        if error:
            self.assertNotEqual(p.returncode, 0, p.stdout)
            self.assertIn(error, p.stderr)
        else:
            self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout

    def build(self, text, signed=False, error=None):
        self.app.unlink(missing_ok=True)
        self.desc.write_bytes(text.encode())
        if signed:
            prepared = self.root / "release.run"
            prepared.unlink(missing_ok=True)
            with signing_key(self.root) as (key, sign):
                self.invoke("--prepare", key, self.desc, prepared, binary=BUILDER)
                self.invoke("--seal", key, prepared, sign(prepared), self.app, binary=BUILDER)
                self.invoke("--verify", key, self.app, binary=BUILDER)
        else:
            self.invoke(self.desc, self.app, binary=BUILDER, error=error)
            self.assertEqual(self.app.is_file(), error is None)

    def plan(self, *args):
        return json.loads(self.invoke("--plan", "--json", *args))

    def test_signed_embedded_and_local(self):
        for embedded in (False, True):
            with self.subTest(embedded=embedded):
                self.build(ZIP_DESC + (directive(ELIDE) if embedded else ""), signed=True)
                if embedded:
                    self.invoke("--plan", BUNDLE, ELIDE, error="cannot override an embedded")
                else:
                    absent = self.plan("--with-python")
                    self.assertIsNone(absent["verified_release"])
                    self.assertIsNone(absent["release_subject"])
                    self.assertIsNone(absent["components"][0]["release_subject"])
                    self.invoke("--plan", REQUIRE, error="missing GitHub release attestation")
                    self.invoke("--archive", self.root / "missing.zip", REQUIRE,
                                error="missing GitHub release attestation")
                proof = [] if embedded else [BUNDLE, ELIDE]
                plan = self.plan(*proof, REQUIRE, "--with-python")
                self.assertTrue(plan["signed"])
                self.assertFalse(plan["trusted_attestation"])
                self.assertEqual(plan["verified_release"], {
                    "repository": "elide-dev/elide", "tag": "v1.7.0-rc.1",
                    "commit": "f060ad684d909629fd5ceef3beb610a6c5ed5de3",
                    "issuer": "GitHub, Inc. / Fulcio Intermediate l1",
                    "identity": "https://dotcom.releases.github.com",
                    "predicate_type": "https://in-toto.io/attestation/release/v0.2",
                })
                self.assertEqual(plan["release_subject"], {"name": BASE, "sha256": SHA})
                self.assertEqual(plan["components"][0]["release_subject"], {"name": PYTHON, "sha256": PY_SHA})
                self.invoke("--plan", *proof, "--require-attestation", error="verified upstream provenance")

    @unittest.skipIf(OS == "macos" and ARCH == "amd64", "example has no Intel Mac payload")
    def test_both_proofs(self):
        example = Path("examples/elide.rhun").read_text()
        self.assertEqual(example.count("@github-v1 "), 1)
        # Legal JSON whitespace takes the signed descriptor to its exact
        # combined limit without changing the statement or its signature.
        text = example.replace("@github-v1 ", directive(ELIDE, compressed=False) + "@github-v1 ")
        text = text.replace("v1.7.0-rc.1 {", "v1.7.0-rc.1 " + " " * (262055 - len(text.encode())) + "{")
        self.assertEqual(len(text.encode()), 262055)
        self.build(text, signed=True)
        plan = self.plan("--require-attestation", REQUIRE, "--installer-format=zip")
        self.assertTrue(plan["trusted_attestation"])
        self.assertEqual(plan["verified_release"]["tag"], "v1.7.0-rc.1")
        self.assertEqual(plan["release_subject"]["sha256"], plan["sha256"])
        self.assertIn("Preview complete", self.invoke("--preview", "--plain", REQUIRE, "--require-attestation"))
        # Both policies pass before destination validation. No network needed.
        out = self.invoke("--events=jsonl-v2", REQUIRE, "--require-attestation", "--prefix", "/",
                          error="invalid prefix")
        result = json.loads(out.splitlines()[-1])
        self.assertEqual(result["release_verification"], "verified")
        self.assertTrue(result["trusted_attestation"])

    def test_zstd_and_signed_mirror_origin(self):
        self.build(ZSTD_DESC)
        plan = self.plan(f"{BUNDLE}={MISE}", REQUIRE)
        self.assertEqual(plan["verified_release"]["repository"], "jdx/mise")
        self.assertEqual(plan["release_subject"], {"name": ZSTD, "sha256": ZSTD_SHA})
        mirror = ZSTD_DESC.replace("https://github.com/jdx/mise/releases/download/v2026.11.1",
                                   "https://cdn.example.invalid/releases")
        self.build(mirror)
        self.invoke("--plan", BUNDLE, MISE, error=MISMATCH)
        self.build(mirror + directive(MISE, compressed=False), signed=True)
        self.assertEqual(self.plan(REQUIRE)["release_subject"], plan["release_subject"])

    def test_replay_and_unbound_assets(self):
        for bad in (ZIP_DESC.replace("elide-dev/elide", "other/elide"),
                    ZIP_DESC.replace("/v1.7.0-rc.1/", "/1.7.0-rc.1/"),
                    ZIP_DESC.replace(BASE, "other.zip"),
                    ZIP_DESC.replace(SHA, "1" * 64),
                    ZIP_DESC.replace(SHA, "blake3:" + SHA)):
            self.build(bad)
            self.invoke("--plan", BUNDLE, ELIDE, error=MISMATCH)
            self.build(bad + directive(ELIDE), error="invalid GitHub release attestation")
        self.build(ZIP_DESC.replace("Elide 1.7.0-rc.1", "Elide 1.6.4"))
        self.invoke("--plan", BUNDLE, ELIDE, error="invalid GitHub release bundle")
        for row in (PY_ROW.replace(PYTHON, "missing.zip"), "component python " + ZIP_ROW):
            self.build(ZIP_DESC.replace(PY_ROW, row))
            self.plan(BUNDLE, ELIDE, REQUIRE)
            self.invoke("--plan", BUNDLE, ELIDE, "--with-python", error=MISMATCH)

    def test_rejected_embedded_evidence_event(self):
        # Change a covered subject in an unsigned installer, keeping the ZIP
        # checksums valid so the embedded release check is what fails.
        self.build(ZIP_DESC + directive(ELIDE))
        with zipfile.ZipFile(self.app) as archive:
            descriptor = archive.read("elide.run")
        changed = descriptor.replace(SHA.encode(), b"1" * 64)
        before = zlib.crc32(descriptor).to_bytes(4, "little")
        after = zlib.crc32(changed).to_bytes(4, "little")
        image = self.app.read_bytes().replace(descriptor, changed)
        self.assertEqual(image.count(before), 2)
        self.app.write_bytes(image.replace(before, after))
        out = self.invoke("--events=jsonl-v2", error="invalid GitHub release attestation")
        result, = [json.loads(line) for line in out.splitlines()]
        self.assertEqual((result["event"], result["ok"], result["release_verification"]),
                         ("result", False, "rejected"))

    def test_invalid_evidence_is_never_ignored(self):
        self.build(ZIP_DESC)
        file = self.root / "release bundle.json"
        raw = ELIDE.read_bytes()
        obj = json.loads(raw)
        env, material = obj["dsseEnvelope"], obj["verificationMaterial"]
        timestamp = material["timestampVerificationData"]["rfc3161Timestamps"][0]["signedTimestamp"]
        fields = [env["payload"], env["signatures"][0]["sig"], material["certificate"]["rawBytes"], timestamp]
        bad = [raw + b"{}", raw + b"\x00", raw[:-12], raw.ljust(512 * 1024 + 1)]
        for field in fields:
            data = bytearray(base64.b64decode(field))
            data[len(data) // 2] ^= 1
            bad.append(raw.replace(field.encode(), base64.b64encode(data)))
        for payload in bad:
            file.write_bytes(payload)
            self.invoke("--plan", BUNDLE, file, error="invalid GitHub release bundle")
        out = self.invoke("--events=jsonl-v2", BUNDLE, file, error="invalid GitHub release bundle")
        self.assertNotIn(file.name, out)
        result, = [json.loads(line) for line in out.splitlines()]
        self.assertEqual((result["v"], result["event"], result["error"]), (2, "result", "setup"))
        self.assertEqual(result["release_verification"], "rejected")
        self.assertFalse(result["trusted_attestation"])
        compressed = directive(ELIDE)
        trailing = base64.b64decode(compressed.split("zlib:")[1]) + b"extra"
        for invalid in (compressed.replace("elide-dev/elide", "other/elide"),
                        compressed.replace("v1.7.0-rc.1", "v1.6.4"),
                        compressed.split("zlib:")[0] + "zlib:" + base64.b64encode(trailing).decode() + "\n"):
            self.build(ZIP_DESC + invalid, error="invalid GitHub release attestation")

    def test_corrupt_local_bytes(self):
        # Keep the signed length exact so we reach the digest gate, even
        # without storing hundreds of MiB of release binaries in the repo.
        for text, size, proof, suffix in ((ZIP_DESC, 643900454, ELIDE, "zip"),
                                           (ZSTD_DESC, 43081122, MISE, "tar.zst")):
            payload = self.root / f"broken.{suffix}"
            payload.write_bytes(b"corrupted archive")
            self.build(text.replace(str(size), str(payload.stat().st_size)) + directive(proof), signed=True)
            dest = self.root / "out"
            for command in (["--prefix", dest], ["--verify-only"], ["--list-files"]):
                self.invoke(*command, "--archive", payload, REQUIRE, error="SHA-256 mismatch")
            self.assertFalse(dest.exists())

    @unittest.skipUnless((OS, ARCH) in {("linux", "amd64"), ("linux", "arm64"),
                                      ("macos", "arm64"), ("windows", "amd64")},
                         "Elide 1.6.4 has no archive for this host")
    def test_real_cdn_only_signed_installer(self):
        self.assertNotIn("github ", CDN_DESC)
        self.build(CDN_DESC, signed=True)
        pin = "--expect-release=elide-dev/elide@v1.6.4"
        options = ["--strict-ci", "--with-python", "--installer-format=zip",
                   "--allow-origin=https://dl.elide.dev", BUNDLE, CDN_BUNDLE, REQUIRE]
        if OS == "linux" and ARCH == "amd64":
            options.append("--libc=glibc")
        self.invoke("--plan", *options, error=MISMATCH)
        self.invoke("--plan", pin, error="missing GitHub release attestation")
        plan = self.plan(*options, pin)
        self.assertEqual(plan["verified_release"]["tag"], "v1.6.4")
        self.assertFalse(plan["add_path"])
        for row in (plan, plan["components"][0]):
            self.assertEqual(row["release_subject"],
                             {"name": row["url"].split("/")[-1], "sha256": row["sha256"]})
        # The trusted builder forwards all constraints. No preliminary plan
        # is required to make the child enforce them.
        cmd = ([] if os.name == "nt" else ["sh"]) + [BUILDER, "--run-stdin",
                self.root / "native-test.gpg", "--", *options]
        for tag in ("v1.6.4", "1.6.4"):
            args = cmd + ["--expect-release", f"elide-dev/elide@{tag}"]
            if tag == "v1.6.4":
                args.append("--preview")
            with self.app.open("rb") as src:
                result = subprocess.run(args, cwd=self.root, env=self.env, timeout=30,
                                        stdin=src, capture_output=True, text=True)
            self.assertEqual(result.returncode == 0, tag == "v1.6.4", result.stderr)
            if result.returncode:
                self.assertIn("invalid GitHub release bundle", result.stderr)
            else:
                self.assertIn("Preview complete", result.stdout)
            self.assertFalse(list(self.root.glob("rhun-run-*")))

    def test_external_pin_for_local_and_embedded_proof(self):
        mirror = ZIP_DESC.replace(URL, "https://cdn.example.org/releases")
        pin = "--expect-release=elide-dev/elide@v1.7.0-rc.1"
        for embedded in (False, True):
            text = mirror + (directive(ELIDE) if embedded else "")
            proof = [] if embedded else [BUNDLE, ELIDE]
            self.build(text)
            self.invoke("--plan", *proof, pin, error="requires a signed installer")
            self.build(text, signed=True)
            plan = self.plan(*proof, pin, "--with-python")
            self.assertEqual(plan["verified_release"]["tag"], "v1.7.0-rc.1")
            self.assertEqual(plan["components"][0]["release_subject"]["sha256"], PY_SHA)
            for wrong in (pin.replace("elide-dev", "other"), pin.replace("@v", "@"),
                          pin.replace("1.7.0-rc.1", "1.6.4"), pin.replace("elide@", "Elide@")):
                out = self.invoke("--events=jsonl-v2", *proof, wrong,
                                  error="does not match --expect-release" if embedded else "invalid GitHub release bundle")
                events = [json.loads(line) for line in out.splitlines()]
                self.assertEqual(events[-1]["release_verification"], "rejected")
                self.assertFalse(any(e["event"] == "selection" for e in events))
        self.invoke("--plan", pin, pin, error="duplicate --expect-release")
        for value in ("owner/repo", "/repo@tag", "owner@tag", "a/b/c@tag", "a/b@", "a/b@tag@more",
                      "a/..@tag", "a/b@*", "https://github.com/a/b@tag"):
            self.invoke("--plan", "--expect-release", value, error="expected --expect-release")

    def test_pinned_cdn_conflicts_and_missing_subjects(self):
        mirror = "https://cdn.example.org/releases"
        args = ["--expect-release=elide-dev/elide@v1.7.0-rc.1", BUNDLE, ELIDE]
        rows = [PY_ROW.replace(PYTHON, "missing.zip"), PY_ROW.replace(PY_SHA, "0" * 64),
                "component python " + ZIP_ROW]
        text = "Elide 1.7.0-rc.1 39\n" + ZIP_ROW
        for i, row in enumerate(rows):
            text += row.replace("component python ", f"component item{i} ")
        self.build(text.replace(URL, mirror), signed=True)
        self.plan(*args)
        for i in range(len(rows)):
            self.invoke(*args, f"--with-item{i}", error=MISMATCH)
        for text in (ZIP_DESC.replace("Elide 1.7.0-rc.1", "Elide 1.6.4").replace(URL, mirror),
                     ZIP_DESC.replace("github.com/elide-dev", "GITHUB.com:443/other"),
                     ZIP_DESC.replace("github.com/elide-dev", "github.com./other"),
                     ZIP_DESC.replace(URL, mirror) + f"github {URL.replace('/v1.', '/1.')}/{PYTHON}\n",
                     ZIP_DESC.replace(URL, mirror) + "github https://api.github.com/repos/other/elide/releases/assets/42\n"):
            self.build(text, signed=True)
            self.invoke(*args, error="invalid GitHub release bundle")


if __name__ == "__main__":
    unittest.main()
