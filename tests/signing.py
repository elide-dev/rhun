"""Run real GnuPG round trips in an isolated, disposable keyring."""
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import BUILDER, run
from ui import terminal


class Signing(unittest.TestCase):
    def test_signed_installer(self):
        with TemporaryDirectory() as tmp, ExitStack() as cleanup:
            root = Path(tmp)
            env = dict(os.environ, GNUPGHOME=tmp)
            cleanup.callback(subprocess.run, ["gpgconf", "--kill", "gpg-agent"], env=env,
                             stderr=subprocess.DEVNULL)

            def gpg(*args):
                return subprocess.check_output(["gpg", "--no-options", "--batch", *args],
                                               env=env, stderr=subprocess.PIPE)

            gpg("--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
                "Rhun disposable test <test@example.invalid>", "rsa2048", "sign", "0")
            key = root / "test.gpg"
            key.write_bytes(gpg("--export"))
            desc, sig, exe = [root / name for name in ("elide.run", "elide.run.sig", "test.exe")]
            source = Path("examples/elide.rhun")
            run(BUILDER, "--prepare", key, source, desc)
            gpg("--digest-algo", "SHA256", "--detach-sign", desc)
            run(BUILDER, "--seal", key, desc, sig, exe)
            with zipfile.ZipFile(exe) as z:
                self.assertIsNone(z.testzip())
                self.assertEqual(z.read(desc.name), desc.read_bytes())
                self.assertEqual(z.read(sig.name), sig.read_bytes())
                self.assertEqual(z.read(desc.name).split(b"\n", 1)[1], source.read_bytes())
                stage_end = z.getinfo(desc.name).header_offset
            gpg("--verify", sig, desc)
            run(BUILDER, "--verify", key, exe)
            plan = run(exe, "--plan", "--require-attestation", "--no-path")
            # Begin a local install and stop on the empty input. The stage and
            # upstream proof are already verified before payload acquisition.
            def panel(app):
                return terminal(app, ["--no-path", "--prefix", root / "app",
                                      "--archive", "/dev/null"], {"HOME": tmp}, ok=False)
            self.assertIn(b"Attestation verified", panel(exe))
            self.assertNotIn(b"Attestation verified", panel("build/elide-install.exe"))
            bare = root / "bare.rhun"
            bare.write_bytes(source.read_bytes().split(b"@github-v1 ")[0])
            unsigned, signed = root / "bare.run", root / "bare.exe"
            run(BUILDER, "--prepare", key, bare, unsigned)
            gpg("--digest-algo", "SHA256", "--detach-sign", unsigned)
            run(BUILDER, "--seal", key, unsigned, root / "bare.run.sig", signed)
            self.assertIn(b"OpenPGP verified", panel(signed))
            self.assertIn("OpenPGP signature", plan)
            self.assertIn("GitHub provenance: elide-dev/runtime", plan)
            run(BUILDER, "--verify", key, "build/elide-install.exe", ok=False)
            cdn = root / "published"
            run(BUILDER, "--bootstrap", "https://downloads.example.org", "products/elide", exe, cdn)
            self.assertEqual((cdn / "installer.exe").read_bytes(), exe.read_bytes())
            run(BUILDER, "--verify", key, cdn / "installer.exe")
            original = exe.read_bytes()
            def streamed(data, *options):
                return subprocess.run(["sh", BUILDER, "--run-stdin", key, "--", *options],
                                      input=data, capture_output=True, timeout=20,
                                      env=dict(env, TMPDIR=tmp, HOME=tmp))
            good = streamed(original, "--plan", "--require-attestation", "--prefix", "path with spaces")
            self.assertEqual(good.returncode, 0, good.stderr)
            self.assertIn(b"Destination: path with spaces", good.stdout)
            self.assertFalse(list(root.glob("rhun-run-*")))
            self.assertNotEqual(streamed(original, "--invalid").returncode, 0)
            self.assertFalse(list(root.glob("rhun-run-*")))
            for data in (original[:-1], original+b"extra", b"echo hello", b""):
                rejected = streamed(data, "--plan")
                self.assertNotEqual(rejected.returncode, 0)
                self.assertFalse(rejected.stdout)
                self.assertNotIn(b"OpenPGP signature and stage", rejected.stderr)
                self.assertFalse(list(root.glob("rhun-run-*")))
            # Preserve runnable code while changing a byte of the stage's ZIP directory.
            for offset in (stage_end - 25, original.index(source.read_bytes()),
                           original.index(sig.read_bytes()) + 100,
                           original.rindex(b"elide.run.sig"), len(original)):
                with self.subTest(offset=offset):
                    modified = bytearray(original)
                    if offset == len(original):
                        modified.extend(b"extra")
                    else:
                        modified[offset] ^= 1
                    exe.write_bytes(modified)
                    run(BUILDER, "--verify", key, exe, ok=False)
                    error = run(exe, "--plan", ok=False)
                    self.assertRegex(error, "integrity check failed|invalid or unsupported OpenPGP")
                    self.assertNotIn("Destination", error)
            exe.write_bytes(original)
            # A valid publisher signature alone cannot satisfy upstream policy.
            plain = root / "no-proof.rhun"
            plain.write_bytes(source.read_bytes().split(b"@github-v1 ")[0])
            prepared = root / "plain.run"
            run(BUILDER, "--prepare", key, plain, prepared)
            gpg("--digest-algo", "SHA256", "--detach-sign", prepared)
            unsigned_proof = root / "no-proof.exe"
            run(BUILDER, "--seal", key, prepared, root / "plain.run.sig", unsigned_proof)
            run(unsigned_proof, "--plan")
            run(unsigned_proof, "--require-attestation", "--plan", ok=False)
            wrong = bytearray(key.read_bytes())
            wrong[40] ^= 1
            other = root / "wrong.gpg"
            other.write_bytes(wrong)
            run(BUILDER, "--verify", other, exe, ok=False)
            desc.write_bytes(desc.read_bytes().replace(b"Elide", b"Other"))
            run(BUILDER, "--seal", key, desc, sig, root / "bad.exe", ok=False)
            self.assertFalse((root / "bad.exe").exists())


if __name__ == "__main__":
    unittest.main()
