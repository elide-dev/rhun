"""Build an offline Rust workspace and install its CLI using the real Rhun APE."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

CRATE = Path(__file__).resolve().parents[1]
BUILDER = CRATE.parent / "build/rhun.exe"
BASE = "https://example.invalid/download"


class RoundTrip(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not BUILDER.is_file():
            raise FileNotFoundError(f"Build {BUILDER} with mise run build first")
        cls.env = dict(os.environ, CARGO_NET_OFFLINE="true", CARGO_TARGET_DIR=str(CRATE / "target"))
        cls.env.pop("RHUN_BUILDER", None)
        subprocess.run(["cargo", "build", "--locked", "--offline"], cwd=CRATE, env=cls.env, check=True)
        cls.env["PATH"] = str(CRATE / "target/debug") + os.pathsep + cls.env["PATH"]
        host = subprocess.check_output(["rustc", "-vV"], env=cls.env, text=True)
        cls.triple = next(line[6:] for line in host.splitlines() if line.startswith("host: "))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="rhun fixture ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.env = dict(self.env, CARGO_TARGET_DIR=str(self.root / "custom build dir"))
        (self.root / "Cargo.toml").write_text('[workspace]\nmembers = ["demo", "other"]\nresolver = "2"\n')
        for name in ("demo", "other"):
            package = self.root / name
            (package / "src").mkdir(parents=True)
            (package / "Cargo.toml").write_text(
                f'[package]\nname = "{name}"\nversion = "1.2.3-rc.1"\nedition = "2021"\n'
            )
            (package / "src/main.rs").write_text('fn main() { println!("hello from Rust"); }')
        self.invoke("cargo", "generate-lockfile", "--offline")

    def invoke(self, *args, ok=True):
        p = subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True)
        self.assertEqual(p.returncode == 0, ok, (args, p.stdout, p.stderr))
        return p.stdout if ok else p.stderr

    def rhun(self, *args, ok=True):
        return self.invoke("cargo", "rhun", "--offline", "--base-url", BASE, *args, ok=ok)

    def test_release(self):
        self.assertIn("found 2 binary targets", self.rhun("--descriptor-only", ok=False))
        self.rhun("--builder", BUILDER, "-p", "demo", "--out-dir", "first")
        first = self.root / "first"
        installer = first / "demo-install.exe"
        cmd = [installer] if os.name == "nt" else ["sh", installer]
        plan = json.loads(self.invoke(*cmd, "--plan", "--json"))
        self.assertEqual(plan["version"], "1.2.3-rc.1")
        archive, = first.glob("*.zip")
        self.assertEqual(plan["url"], f"{BASE}/{archive.name}")
        self.assertEqual(plan["sha256"], hashlib.sha256(archive.read_bytes()).hexdigest())
        launcher = "bin/demo.exe" if os.name == "nt" else "bin/demo"
        with zipfile.ZipFile(archive) as z:
            self.assertEqual(z.namelist(), [launcher])
            info = z.getinfo(launcher)
            self.assertEqual(info.date_time, (1980, 1, 1, 0, 0, 0))
            self.assertEqual((info.external_attr >> 16) & 0o777, 0o755)
            self.assertEqual(plan["inventory"], dict(entries=1, expanded_bytes=info.file_size, roots=["bin"]))
        self.invoke(*cmd, "--prefix", "installed", "--archive", archive)
        binary = self.root / "installed" / launcher
        self.assertEqual(self.invoke(binary).strip(), "hello from Rust")
        # Repackage the installed executable. No Cargo manifest is required.
        (self.root / "Cargo.toml").unlink()
        args = ["--artifact", f"{self.triple}={binary}", "--bin", "demo", "--release-version", plan["version"]]
        self.rhun("--descriptor-only", "--out-dir", "second", *args)
        for path in (archive, first / "demo.rhun"):
            self.assertEqual(path.read_bytes(), (self.root / "second" / path.name).read_bytes())
        self.rhun("--descriptor-only", "--out-dir", "first", *args, ok=False)
        self.assertEqual(self.invoke(binary).strip(), "hello from Rust")
        self.rhun("--descriptor-only", *args, *args[:2], ok=False)
        foreign = "x86_64-unknown-linux-gnu" if self.triple.startswith("aarch64") else "aarch64-apple-darwin"
        self.rhun("--descriptor-only", "--artifact", f"{foreign}={binary}", *args[2:], ok=False)
        self.rhun("--builder", binary, "--out-dir", "failed", *args, ok=False)
        self.assertFalse((self.root / "failed").exists())

    def test_bad_inputs(self):
        for base in ["http://example.org", "https://user:password@example.org", "https://example.org/?key=abc",
                     "https://example.org/#fragment", "https://example.org/\nquestion path x"]:
            self.invoke("cargo", "rhun", "--descriptor-only", "--base-url", base, ok=False)
        args = ["--descriptor-only", "--artifact", f"{self.triple}=Cargo.toml", "--release-version", "1.0"]
        for name in ["../demo", "NUL", "demo.exe", "abc\ncontents", "x" * 32]:
            self.assertIn("invalid portable binary name", self.rhun(*args, "--bin", name, ok=False))
        self.assertIn("checking Cargo.toml", self.rhun(*args, "--bin", "demo", ok=False))
        self.assertIn("unsupported Rust", self.rhun("--descriptor-only", "-p", "demo",
                                                   "--target", "wasm32-unknown-unknown", ok=False))


if __name__ == "__main__":
    unittest.main()
