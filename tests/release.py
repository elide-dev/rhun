"""Offline checks for release naming, annotated tags and publishable files."""
from copy import deepcopy
import hashlib
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / ".github" / "release.py"
spec = importlib.util.spec_from_file_location("rhun_release", SCRIPT)
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)

VERSION = "0.1.0"
COMMIT = "0123456789abcdef" * 2 + "01234567"
BUILDER = b"test builder\x00\xff"
DIGEST = hashlib.sha256(BUILDER).hexdigest()
TAG = {
    "tag": "release-please-0.1.0",
    "tagger": {"email": "elidebot@elide.dev"},
    "object": {"type": "commit", "sha": COMMIT},
    "verification": {"verified": True, "reason": "valid"},
}


class Release(unittest.TestCase):
    def test_workflows_and_verifier_pin_the_same_signer_revision(self):
        workflows = SCRIPT.parent / "workflows"
        shared = release.WORKFLOW.removeprefix("https://github.com/")
        self.assertIn(f"uses: {shared}\n", (workflows / "job.publish.yml").read_text())
        tag_signer = shared.replace("sign-release-assets.yml", "release-please.yml")
        self.assertIn(f"uses: {tag_signer}\n", (workflows / "on.push.yml").read_text())
        guide = (SCRIPT.parents[1] / "docs/releases.md").read_text()
        self.assertIn(release.WORKFLOW, guide)
        self.assertIn(release.SIGNER, guide)

    def test_short_version(self):
        for full, short in ((VERSION, "0.1"), ("10.22.0", "10.22"), ("2.0.0", "2.0")):
            self.assertEqual(release.short_version(full), short)
        for invalid in ("", "0.1", "0.1.1", "0.1.00", "00.1.0", "0.01.0", "v0.1.0",
                        "-1.0.0", "0x1x0", "0.1.0-rc.1", "0.1.0+build", "0.1.0\n"):
            with self.subTest(version=invalid), self.assertRaises(ValueError):
                release.short_version(invalid)

    def test_annotated_tag(self):
        release.check_tag(deepcopy(TAG), VERSION, COMMIT)
        for section, field, bad in (
            (None, "tag", "0.1.0"),
            (None, "tag", "release-please-0.2.0"),
            ("tagger", "email", "elidebot@elide.dev.example"),
            ("object", "type", "tag"),
            ("object", "sha", "f" * 40),
            ("verification", "verified", False),
            ("verification", "reason", "unsigned"),
        ):
            for missing in (False, True):
                tag = deepcopy(TAG)
                fields = tag[section] if section else tag
                if missing:
                    del fields[field]
                else:
                    fields[field] = bad
                with self.subTest(section=section, field=field, missing=missing, bad=bad):
                    with self.assertRaises(ValueError):
                        release.check_tag(tag, VERSION, COMMIT)


class Staging(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name) / "download"
        self.output = Path(temp.name) / "publish"
        self.source.mkdir()
        (self.source / "rhun.exe").write_bytes(BUILDER)
        (self.source / "elide-install.exe").write_bytes(b"development installer")
        (self.source / "SHA256SUMS").write_bytes(b"old CI manifest\n")

    def test_release_files(self):
        release.stage(self.source, self.output, VERSION, COMMIT, DIGEST)
        self.assertEqual({p.name for p in self.output.iterdir()},
                         {"rhun.exe", "release.json", "SHA256SUMS"})
        self.assertEqual((self.output / "rhun.exe").read_bytes(), BUILDER)
        metadata = (self.output / "release.json").read_bytes()
        self.assertEqual(json.loads(metadata),
                         {"version": "0.1", "commit": COMMIT, "sha256": DIGEST})
        checksums = (self.output / "SHA256SUMS").read_text(encoding="ascii")
        self.assertCountEqual(checksums.splitlines(),
                              [f"{DIGEST}  rhun.exe",
                               f"{hashlib.sha256(metadata).hexdigest()}  release.json"])

    def test_invalid_inputs(self):
        for commit, digest in ((COMMIT, "0" * 64), (COMMIT[:-1], DIGEST),
                               ("g" * 40, DIGEST), (COMMIT.upper(), DIGEST)):
            with self.subTest(commit=commit, digest=digest):
                with self.assertRaises(ValueError):
                    release.stage(self.source, self.output, VERSION, commit, digest)
                self.assertFalse(self.output.exists())

    def test_existing_directory_is_untouched(self):
        self.output.mkdir()
        sentinel = self.output / "rhun.exe"
        sentinel.write_bytes(b"previous release")
        with self.assertRaises((FileExistsError, ValueError)):
            release.stage(self.source, self.output, VERSION, COMMIT, DIGEST)
        self.assertEqual(list(self.output.iterdir()), [sentinel])
        self.assertEqual(sentinel.read_bytes(), b"previous release")


if __name__ == "__main__":
    unittest.main()
