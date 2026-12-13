"""Generate a disposable signed, four-role TUF fixture. All file IO is local."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
import zipfile

CRATE = Path(__file__).resolve().parent
PREFIX = "products/tool/1.0.0"
ROLES = ("root", "timestamp", "snapshot", "targets")


def canonical(data):
    # This synthetic fixture uses only simple ASCII strings and integers.
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode()


def description(path):
    data = path.read_bytes()
    return {"length": len(data), "hashes": {"sha256": hashlib.sha256(data).hexdigest()}}


class Gate(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        env = dict(os.environ, CARGO_TARGET_DIR=str(CRATE / "target"))
        subprocess.run(["cargo", "build", "--offline", "--locked"], cwd=CRATE, env=env, check=True)
        cls.exe = CRATE / "target/debug" / ("rhun-tuf.exe" if os.name == "nt" else "rhun-tuf")

    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name)
        self.meta = self.work / "metadata"
        self.meta.mkdir()
        self.stage = self.work / "staged release"
        (self.stage / "assets").mkdir(parents=True)
        self.archive = self.stage / "assets/tool.zip"
        with zipfile.ZipFile(self.archive, "w") as z:
            z.writestr("bin/tool", "example")
        for name in ("installer.exe", "install.ps1", "install.sh"):
            (self.stage / name).write_bytes(name.encode())
        keys, self.ids = {}, {}
        for role in ROLES:
            path = f"{role}.pem"
            self.openssl("genpkey", "-algorithm", "ED25519", "-out", path)
            der = self.openssl("pkey", "-in", path, "-pubout", "-outform", "DER")
            key = {"keytype": "ed25519", "scheme": "ed25519", "keyval": {"public": der[-32:].hex()}}
            self.ids[role] = hashlib.sha256(canonical(key)).hexdigest()
            keys[self.ids[role]] = key
        roles = {role: {"keyids": [key_id], "threshold": 1} for role, key_id in self.ids.items()}
        self.publish("root", keys=keys, roles=roles, consistent_snapshot=False)
        self.repository()

    def openssl(self, *args):
        return subprocess.check_output(["openssl", *args], cwd=self.work)

    def publish(self, role, version=1, expires="2099-01-01T00:00:00Z", **properties):
        data = dict(_type=role, spec_version="1.0.0", expires=expires, version=version, **properties)
        (self.work / "body").write_bytes(canonical(data))
        sig = self.openssl("pkeyutl", "-sign", "-rawin", "-inkey", f"{role}.pem", "-in", "body")
        path = (self.work if role == "root" else self.meta) / f"{role}.json"
        path.write_bytes(canonical(dict(signed=data, signatures=[dict(keyid=self.ids[role], sig=sig.hex())])))
        return {path.name: dict(version=version, **description(path))}

    def repository(self, version=1, **options):
        files = {PREFIX + "/" + p.relative_to(self.stage).as_posix(): description(p)
                 for p in self.stage.rglob("*") if p.is_file()}
        targets = self.publish("targets", version, targets=files)
        snapshot = self.publish("snapshot", version, meta=targets)
        self.publish("timestamp", version, meta=snapshot, **options)

    def verify(self, *args, prefix=PREFIX, error=None):
        output = subprocess.run([self.exe, "--root", "root.json", "--metadata", self.meta,
                                 "--release", self.stage, "--prefix", prefix, *args],
                                cwd=self.work, text=True, capture_output=True)
        if error is None:
            self.assertEqual(output.returncode, 0, output.stderr)
            self.assertIn("Verified 4 TUF targets", output.stdout)
        else:
            self.assertNotEqual(output.returncode, 0)
            self.assertIn(error, output.stderr)

    def test_release(self):
        self.verify()
        self.verify(prefix="products/tool/2.0.0", error="unsigned release file")
        self.verify(prefix="products/../tool", error="relative versioned target prefix")
        for path in self.stage.rglob("*"):
            if path.is_file():
                original = path.read_bytes()
                path.write_bytes(bytes([original[0] ^ 1]) + original[1:])
                self.verify(error="SHA-256 mismatch")
                path.write_bytes(original)
        self.archive.write_bytes(b"short")
        self.verify(error="length mismatch")
        self.archive.unlink()
        self.verify(error="signed target missing")

    def test_extra_file(self):
        extra = self.stage / "rogue.exe"
        extra.write_text("unexpected")
        self.verify(error="unsigned release file")
        if os.name != "nt":
            extra.unlink()
            extra.symlink_to(self.archive)
            self.verify(error="regular release file")

    def test_metadata(self):
        for role in ROLES:
            path = (self.work if role == "root" else self.meta) / f"{role}.json"
            original = path.read_bytes()
            document = json.loads(original)
            document["signatures"][0]["sig"] = "00" * 64
            path.write_bytes(canonical(document))
            self.verify(error="verifying TUF metadata")
            path.write_bytes(original)
        self.repository(expires="2001-01-01T00:00:00Z")
        self.verify(error="verifying TUF metadata")

    def test_rollback(self):
        (self.work / "state").mkdir()
        self.repository(2)
        self.verify("--state", "state")
        self.repository(1)
        self.verify("--state", "state", error="verifying TUF metadata")


if __name__ == "__main__":
    unittest.main()
