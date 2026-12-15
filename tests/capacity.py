"""Offline size and row boundaries for attested, signed portable installers."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from native_descriptor import signing_key
from provenance import ASSETS, PROOF, RELEASE
from test import ARCH, BUILDER, OS, run

MAX_RAW = 262055  # A 256 KiB slot minus the stage hash header and terminating NUL.


def descriptor(count):
    # Keep the entire publication and reuse two real signed ZIPs under a
    # synthetic local variant. Only the selection labels change. No downloads.
    base, overlay = [i for i, row in enumerate(ASSETS) if row[-1].endswith(".zip")][:2]
    rows = [RELEASE.splitlines()[0]]
    proof = PROOF[:6]
    for n in range(1, count + 1):
        i = base if n == 1 else overlay
        prefix = "" if n == 1 else f"component part{n} "
        rows.append(f"{prefix}{OS} {ARCH} base capacity " + " ".join(ASSETS[i][-4:]))
        pair = 6 + 2 * i
        proof.extend(PROOF[pair:pair + 2])
    return ("\n".join(rows + [" ".join(proof)]) + "\n").encode()


class Capacity(unittest.TestCase):
    def test_signed_descriptors(self):
        with TemporaryDirectory() as tmp, signing_key(tmp) as (key, sign):
            source = Path(tmp) / "release.rhun"
            for count in (63, 82, 128):
                with self.subTest(rows=count):
                    data = descriptor(count)
                    if count == 128:
                        # A complete signed publication can use the extra
                        # proof space. Keep non-proof bytes within 0.9's cap.
                        data = data.ljust(150000, b"\n")
                        self.assertEqual(len(data), 150000)
                    source.write_bytes(data)
                    message = Path(tmp) / f"{count}.run"
                    setup = Path(tmp) / f"{count}.exe"
                    run(BUILDER, "--prepare", key, source, message)
                    self.assertEqual(message.read_bytes().split(b"\n", 1)[1], data)
                    result = run(BUILDER, "--seal", key, message, sign(message), setup)
                    self.assertIn(f"{count} distributions", result)
                    run(BUILDER, "--verify", key, setup)
                    # Selecting 64 overlays is independent of the 128-row cap.
                    names = [f"part{n}" for n in range(65, 129)] if count == 128 else [f"part{count}"]
                    args = ["--plan", "--json", "--no-banner", "--no-path", "--capacity",
                            "--prefix", tmp, "--require-attestation", *("--with-" + name for name in names)]
                    plan = json.loads(run(setup, *args))
                    self.assertTrue(plan["trusted_attestation"])
                    self.assertEqual([c["name"] for c in plan["components"]], names)
                    if count == 128:
                        self.assertIn("64 components", run(setup, *args, "--with-part64", ok=False))

    def test_diagnostics(self):
        with TemporaryDirectory() as tmp, signing_key(tmp) as (key, _):
            source = Path(tmp) / "release.rhun"
            message = Path(tmp) / "rejected.run"

            def reject(data, diagnostic):
                source.write_bytes(data)
                error = run(BUILDER, "--prepare", key, source, message, ok=False)
                self.assertIn(diagnostic, error)
                self.assertFalse(message.exists())

            data = descriptor(128)
            reject(data.ljust(MAX_RAW + 1, b"\n"), "262055")
            reject(descriptor(129), "128 distribution rows")
            # A valid signature for another archive and a mismatched subject
            # exercise separate branches of provenance verification.
            reject(data.rsplit(b" ", 1)[0] + b" " + PROOF[7].encode() + b"\n", "distribution row 128")
            rows, proof = data.split(b"@github-v1 ")
            prefix, digest, url = rows.rsplit(b" ", 2)
            reject(prefix + b" " + b"0" * len(digest) + b" " + url + b"@github-v1 " + proof,
                   "distribution row 128")


if __name__ == "__main__":
    unittest.main()
