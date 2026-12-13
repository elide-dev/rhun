"""Exercise native descriptor policy with real OpenPGP signatures, offline."""
from contextlib import contextmanager
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

from test import BUILDER, run


@contextmanager
def signing_key(root):
    """Yield the public key and detached signer for a disposable test keyring."""
    with TemporaryDirectory() as home:
        env = dict(os.environ, GNUPGHOME=home)
        if os.name == "nt":
            # Git for Windows uses MSYS paths internally. Keep gpg and its
            # agent on one installation with the same private home directory.
            tools = Path(os.environ["ProgramFiles"]) / "Git/usr/bin"
            if (tools / "gpg.exe").exists():
                env["PATH"] = str(tools) + os.pathsep + env["PATH"]
                env["GNUPGHOME"] = subprocess.check_output(
                    [tools / "cygpath.exe", "-u", home], text=True).strip()

        def gpg(*args, data=b""):
            result = subprocess.run([shutil.which("gpg", path=env["PATH"]), "--no-options",
                                     "--batch", *args], input=data, env=env,
                                    capture_output=True, timeout=45)
            if result.returncode:
                raise AssertionError(result.stderr.decode(errors="replace"))
            return result.stdout

        def sign(descriptor):
            signature = Path(str(descriptor) + ".sig")
            signature.write_bytes(gpg("--digest-algo", "SHA256", "--detach-sign",
                                      data=descriptor.read_bytes()))
            return signature

        try:
            # Stream binary input and output across the native/MSYS boundary.
            gpg("--generate-key", data=b"""Key-Type: RSA
Key-Length: 2048
Key-Usage: sign
Name-Real: Native fixture
Name-Email: test@example.invalid
Expire-Date: 0
%no-protection
%commit
""")
            key = Path(root) / "native-test.gpg"
            key.write_bytes(gpg("--export"))
            yield key, sign
        finally:
            subprocess.run([shutil.which("gpgconf", path=env["PATH"]), "--kill", "gpg-agent"],
                           env=env, stderr=subprocess.DEVNULL)


HEADER = "Example 1 39\n"
PIN = "publisher sha256 " + "ab" * 32 + "\n"
TEAM = "publisher team AB12CD34EF"
ORIGIN = "https://origin.example/"
CDN = "https://cdn.example"
PREFIX = "example/1"


def row(os_name, kind, flavor="default"):
    return (f"{os_name} amd64 base {flavor} {kind} 42 "
            f"{'a' * 64} {ORIGIN}setup.{kind}\n")


MSI = row("windows", "msi") + PIN
EXE = row("windows", "exe", "wizard") + PIN
PKG = row("macos", "pkg") + TEAM + "\n"
DMG = row("macos", "dmg", "wizard") + TEAM + " Example Setup.app\n"
PORTABLE = row("windows", "zip", "portable")


class NativeDescriptor(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / "input.rhun"
        self.release = self.root / "release.rhun"
        self.exe = self.root / "setup.exe"

    def test_sign_rewrite_and_tamper(self):
        text = HEADER + MSI + EXE + PKG + DMG + PORTABLE
        self.source.write_bytes(text.replace("\n", "\r\n").encode())
        run(BUILDER, "--cdn", CDN, PREFIX, self.source, self.release)
        self.assertEqual(self.release.read_text(), text.replace(ORIGIN, f"{CDN}/{PREFIX}/assets/"))
        with signing_key(self.root) as (key, sign):
            desc = self.root / "elide.run"
            run(BUILDER, "--prepare", key, self.release, desc)
            sig = sign(desc)
            run(BUILDER, "--seal", key, desc, sig, self.exe)
            run(BUILDER, "--verify", key, self.exe)
            run(self.exe, "--list")
            with zipfile.ZipFile(self.exe) as z:
                self.assertEqual(z.read("elide.run").split(b"\n", 1)[1], self.release.read_bytes())
            run(BUILDER, "--bootstrap", CDN, PREFIX, self.exe, self.root / "public")
            raw = self.exe.read_bytes()
            for field in (PIN.strip(), TEAM, "Example Setup.app", "setup.msi"):
                with self.subTest(field=field):
                    replacement = field[:-1] + "7"
                    self.exe.write_bytes(raw.replace(field.encode(), replacement.encode(), 1))
                    run(BUILDER, "--verify", key, self.exe, ok=False)
                    self.assertIn("OpenPGP key/signature", run(self.exe, "--list", ok=False))
            desc.write_bytes(desc.read_bytes().replace(b"AB12CD34EF", b"AB12CD34EG"))
            run(BUILDER, "--seal", key, desc, sig, self.root / "changed.exe", ok=False)

    def test_reject_unsigned_native_at_build_and_launch(self):
        self.source.write_text(HEADER + PORTABLE + MSI)
        self.assertIn("require a signed descriptor", run(BUILDER, self.source, self.exe, ok=False))
        self.assertFalse(self.exe.exists())

        # Reuse a real unsigned stage and insert a native directive directly.
        # Keep the stage hash, offsets and sizes valid to reach the policy gate.
        plain = row("windows", "zip").rstrip("\n").ljust(len(MSI) - 1, "x") + "\n"
        self.source.write_text(HEADER + plain)
        run(BUILDER, self.source, self.exe)
        self.exe.write_bytes(self.exe.read_bytes().replace(plain.encode(), MSI.encode()))
        self.assertIn("require a signed descriptor", run(self.exe, "--list", ok=False))

    def test_reject_ambiguous_or_unsafe_rows(self):
        cases = [
            row("windows", "exe"), row("macos", "pkg"), PIN + MSI, MSI + PIN,
            row("windows", "msi") + TEAM + "\n", row("macos", "pkg") + PIN,
            row("linux", "msi") + PIN, row("macos", "exe") + PIN,
            row("windows", "pkg") + TEAM + "\n", PORTABLE + PIN,
            MSI + "contents 1 42 bin\n", PKG + "contents 1 42 bin\n",
            MSI.replace("ab", "AB"), MSI.replace("ab", "a", 1), MSI.rstrip() + "0\n",
            PKG.replace("AB", "ab"), PKG.replace("AB", "A"), PKG.rstrip() + "0\n",
            PKG.rstrip() + " Unexpected.app\n", MSI + row("windows", "zip"),
            row("windows", "store") + MSI, MSI + row("windows", "exe") + PIN,
            MSI + row("windows", "zip").replace("base", "avx2"),
            MSI.replace("default", "allow-native"), MSI + MSI,
        ]
        for member in ("", "A.txt", "A.app/../B.app", "../A.pkg", "-x.pkg", "/A.app",
                       "A\\B.pkg", "A:B.app", "A\tB.app", "$(bad).app", "a" * 252 + ".pkg"):
            cases.append(DMG.replace("Example Setup.app", member))
        for body in cases:
            with self.subTest(body=body):
                self.source.write_text(HEADER + body)
                error = run(BUILDER, "--cdn", CDN, PREFIX, self.source, self.release, ok=False)
                self.assertIn("invalid release descriptor", error)
                self.assertFalse(self.release.exists())

    def test_dmg_with_named_package_and_cpu_variants(self):
        text = HEADER + DMG.replace("Setup.app", "Setup.pkg") + MSI + MSI.replace("base", "avx2")
        self.source.write_text(text)
        run(BUILDER, "--cdn", CDN, PREFIX, self.source, self.release)
        self.assertIn(TEAM + " Example Setup.pkg\n", self.release.read_text())


if __name__ == "__main__":
    unittest.main()
