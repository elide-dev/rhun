"""Exercise the real Elide signatures offline without querying GitHub or Sigstore."""
import base64
import copy
import json
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from test import BUILDER, run

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import elide

EXAMPLE = Path("examples/elide.rhun").read_text()
RELEASE, LINE = EXAMPLE.rstrip().rsplit("\n", 1)
PROOF = LINE.split(" ")
ASSETS = [line.split(" ") for line in RELEASE.splitlines() if " https://" in line]


def changed(field):
    """Keep the input well-formed, but change one byte."""
    i = len(field) // 2
    return field[:i] + ("a" if field[i] != "a" else "b") + field[i + 1:]


class Provenance(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.desc = Path(tmp.name) / "input.rhun"
        self.exe = Path(tmp.name) / "setup.exe"

    def reject(self, proof=PROOF, release=RELEASE):
        self.desc.write_bytes((release + "\n" + " ".join(proof) + "\n").encode())
        error = run(BUILDER, self.desc, self.exe, ok=False)
        self.assertIn("invalid build signature or GitHub provenance", error)
        self.assertFalse(self.exe.exists())

    def test_authenticate_all_fields(self):
        self.assertEqual(PROOF[:3], ["@github-v1", elide.REPO, elide.COMMIT])
        self.assertEqual(len(PROOF), 6 + 2 * len(ASSETS))
        for i in range(1, len(PROOF)):
            with self.subTest(field=i):
                proof = PROOF.copy()
                proof[i] = changed(proof[i])
                self.reject(proof)
        # All signatures and keys are genuine, but correspond to other assets.
        self.reject(PROOF[:6] + PROOF[8:10] + PROOF[6:8] + PROOF[10:])
        self.reject(PROOF[:-1])
        self.reject(PROOF + [PROOF[-1]])

    def test_subject_binding(self):
        # A valid digest alone must not authorize a different file name.
        for asset in ASSETS:
            digest, url = asset[-2:]
            with self.subTest(asset=url):
                self.reject(release=RELEASE.replace(url, url + ".other"))
                self.reject(release=RELEASE.replace(digest, changed(digest)))

    @unittest.skipUnless(shutil.which("openssl"), "OpenSSL required for a temporary signing key")
    def test_signed_malformed_statements(self):
        # Re-sign malformed payloads so they exercise the statement parser as
        # well as the signature verifier. This key is test-local and untrusted.
        key = self.desc.with_suffix(".pem")
        subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey",
                        "-noout", "-out", key], check=True)
        pub = subprocess.check_output(["openssl", "pkey", "-in", key, "-pubout",
                                       "-outform", "DER"])

        def with_payload(raw):
            pae = f"DSSEv1 28 application/vnd.in-toto+json {len(raw)} ".encode() + raw
            sig = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key], input=pae)
            proof = PROOF.copy()
            proof[3:6] = [base64.b64encode(field).decode() for field in (pub, sig, raw)]
            return proof

        payload = base64.b64decode(PROOF[5])
        self.desc.write_bytes((RELEASE + "\n" + " ".join(with_payload(payload)) + "\n").encode())
        run(BUILDER, self.desc, self.exe)
        self.exe.unlink()
        ref = "refs/tags/v" + RELEASE.split()[1]
        tagged = payload.replace(b"refs/heads/main", ref.encode()).replace(b"workflow_dispatch", b"push")
        proof = with_payload(tagged)
        self.reject(proof)
        proof.insert(3, ref)
        self.desc.write_text(RELEASE + "\n" + " ".join(proof) + "\n")
        run(BUILDER, self.desc, self.exe)
        self.assertEqual(json.loads(run(self.exe, "--plan", "--json", "--no-banner"))["ref"], ref)
        self.exe.unlink()
        wrong = with_payload(tagged.replace(ref.encode(), b"refs/tags/v9.9"))
        wrong.insert(3, "refs/tags/v9.9")
        self.reject(wrong)
        first = payload.split(b'"subject":[', 1)[1].split(b'}},', 1)[0] + b'}},'
        for bad in (payload.replace(first, first * 2),
                    payload.replace(b"github-hosted", b"self-hosted"),
                    payload.replace(b'"subject":[', b'"subject":[],"subject":['),
                    payload + b'\0', payload + b'{}', payload[:-1]):
            self.reject(with_payload(bad))

    def test_installer_checks_the_proof(self):
        self.desc.write_bytes(EXAMPLE.encode())
        run(BUILDER, self.desc, self.exe)
        self.assertIn("Elide", run(self.exe, "--plan"))
        # A development build carries valid proofs but no authenticated key pins.
        run(self.exe, "--require-attestation", "--plan", ok=False)
        original = self.exe.read_bytes()
        for i in (4, -1):
            with self.subTest(signature=i):
                self.exe.write_bytes(original.replace(PROOF[i].encode(), changed(PROOF[i]).encode()))
                error = run(self.exe, "--plan", ok=False)
                self.assertIn("invalid build signature or GitHub provenance", error)

    def test_publisher_policy(self):
        # Simulate gh's verified output to exercise the additional identity and
        # subject constraints applied by the release generator before export.
        statement = json.loads(base64.b64decode(PROOF[5]))
        cert = {
            "issuer": elide.ISSUER, "subjectAlternativeName": elide.PUBLISH,
            "sourceRepositoryIdentifier": elide.REPO_ID,
            "sourceRepositoryOwnerIdentifier": elide.OWNER_ID,
            "runnerEnvironment": "github-hosted", "sourceRepositoryDigest": elide.COMMIT,
            "sourceRepositoryRef": "refs/heads/main", "buildSignerDigest": elide.COMMIT,
            "sourceRepositoryURI": f"https://github.com/{elide.REPO}",
            "buildSignerURI": elide.PUBLISH, "buildConfigDigest": elide.COMMIT,
            "buildTrigger": "workflow_dispatch",
        }
        ts = {"type": "TimestampAuthority", "uri": "timestamp.githubapp.com"}
        record = {
            "verificationResult": {"signature": {"certificate": cert},
                                   "verifiedTimestamps": [ts], "statement": statement},
            "attestation": {"bundle": {"dsseEnvelope": {
                "payloadType": "application/vnd.in-toto+json", "payload": PROOF[5],
                "signatures": [{"sig": PROOF[4]}]}}},
        }
        digest, url = ASSETS[0][-2:]
        name = url.split("/")[-1]
        with patch.object(elide, "key", return_value=PROOF[3]):
            self.assertEqual(elide.publication(record, name, digest), tuple(PROOF[3:6]))
            for field in cert:
                with self.subTest(field=field), self.assertRaises(ValueError):
                    bad = copy.deepcopy(record)
                    bad["verificationResult"]["signature"]["certificate"][field] = "other"
                    elide.publication(bad, name, digest)
            with self.assertRaises(ValueError):
                elide.publication(record, name, changed(digest))
            with self.assertRaises(ValueError):
                record["verificationResult"]["verifiedTimestamps"] = []
                elide.publication(record, name, digest)


if __name__ == "__main__":
    unittest.main()
