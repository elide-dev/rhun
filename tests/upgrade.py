"""Exercise publication with and without a previous Elide ownership manifest."""
import hashlib
import json
import os
import subprocess
import unittest
import zipfile

import test as fixture


class Upgrade(unittest.TestCase):
    def setUp(self):
        fixture.Installer.setUp(self)
        self.manifest = self.dest / ".elide-manifest"

    def package(self, files, link=None, component=None):
        with zipfile.ZipFile(self.zip, "w") as archive:
            for name, data in files.items():
                archive.writestr(name, data)
            if link:
                alias = zipfile.ZipInfo("bin/alias")
                alias.external_attr = 0o120777 << 16
                archive.writestr(alias, link)
        data = self.zip.read_bytes()
        descriptor = (
            "Elide 2.1 88\nmanifest .elide-manifest\n"
            f"{fixture.OS} {fixture.ARCH} base default zip {len(data)} "
            f"{hashlib.sha256(data).hexdigest()} https://example.invalid/a.zip\n")
        if component:
            extra = self.root / "python.zip"
            with zipfile.ZipFile(extra, "w") as archive:
                for name, data in component.items():
                    archive.writestr(name, data)
            data = extra.read_bytes()
            descriptor += (
                f"component python {fixture.OS} {fixture.ARCH} base default zip {len(data)} "
                f"{hashlib.sha256(data).hexdigest()} https://example.invalid/python.zip\n")
            self.component = f"--with-python={extra}"
        self.desc.write_text(descriptor)
        self.exe.unlink(missing_ok=True)
        fixture.run(fixture.BUILDER, self.desc, self.exe)

    def install(self, *args, ok=True):
        result = fixture.run(self.exe, "--archive", self.zip,
                             f"--install-dir={self.dest}", *args, ok=ok)
        self.assertFalse(list(self.root.glob("dest.install-*")))
        return result

    def test_missing_parents(self):
        self.dest = self.root / "new" / "nested" / "dest"
        self.package({"bin/elide": "installed"})
        self.install()
        self.assertEqual((self.dest / "bin/elide").read_text(), "installed")

    def test_reinstall_and_prune(self):
        old = {"bin/elide": "old", "lib/retired.so": "obsolete"}
        self.package(old)
        self.install()
        self.assertCountEqual(self.manifest.read_text().splitlines(), old)
        custom = self.dest / "lib/user.so"
        custom.write_text("private")
        self.install()
        self.assertEqual(custom.read_text(), "private")
        new = {"bin/elide": "new", "lib/plugin.so": "plugin"}
        self.package(new)
        self.install("--plan")
        self.assertEqual((self.dest / "bin/elide").read_text(), "old")
        self.install()
        self.assertCountEqual(self.manifest.read_text().splitlines(), new)
        self.assertEqual((self.dest / "bin/elide").read_text(), "new")
        self.assertFalse((self.dest / "lib/retired.so").exists())
        self.assertEqual(custom.read_text(), "private")

    def test_import_existing_manifest(self):
        self.dest.mkdir(mode=0o700)
        (self.dest / "elide").write_text("old")
        (self.dest / "retired").write_text("old")
        (self.dest / "notes").write_text("keep")
        self.manifest.write_bytes(b"elide\r\nmissing/file\r\nretired")
        self.manifest.chmod(0o600)
        self.package({"elide": "updated"})
        self.install()
        self.assertEqual((self.dest / "elide").read_text(), "updated")
        self.assertEqual((self.dest / "notes").read_text(), "keep")
        self.assertFalse((self.dest / "retired").exists())
        self.assertEqual(self.manifest.read_bytes(), b"elide\n")

    def test_collision_rolls_back_files_dirs_and_manifest(self):
        self.dest.mkdir(mode=0o700)
        conflict = self.dest / "local"
        conflict.mkdir(mode=0o700)
        (conflict / "tool").write_text("private")
        self.package({"bin/elide": "old", "lib/retired": "restore"})
        self.install()
        receipt = self.manifest.read_bytes()
        self.package({"bin/elide": "new", "new/file": "added", "local/tool": "replace"})
        self.assertIn("unowned path local/tool", self.install(ok=False))
        self.assertEqual((self.dest / "bin/elide").read_text(), "old")
        self.assertEqual((self.dest / "lib/retired").read_text(), "restore")
        self.assertEqual((conflict / "tool").read_text(), "private")
        self.assertEqual(self.manifest.read_bytes(), receipt)
        self.assertFalse((self.dest / "new").exists())

    def test_existing_directory_without_manifest(self):
        self.dest.mkdir(mode=0o700)
        (self.dest / "tool").write_text("keep")
        self.package({"tool": "unexpected"})
        self.install(ok=False)
        self.assertEqual((self.dest / "tool").read_text(), "keep")
        self.assertFalse(self.manifest.exists())
        self.package({"bin/elide": "new"})
        self.install()
        self.assertEqual(self.manifest.read_text(), "bin/elide\n")
        self.assertEqual((self.dest / "tool").read_text(), "keep")

    def test_components_share_one_manifest(self):
        self.package({"bin/elide": "base"},
                     component={"bin/elide": "extended", "lib/python": "extra"})
        self.install(self.component)
        self.assertEqual((self.dest / "bin/elide").read_text(), "extended")
        self.assertCountEqual(self.manifest.read_text().splitlines(), ["bin/elide", "lib/python", ":component python"])
        plan = json.loads(fixture.run(self.exe, "--plan", "--json", "--no-banner", "--prefix", self.dest))
        self.assertTrue(plan["components"][0]["keeping"])
        self.assertFalse(plan["components"][0]["requested"])
        self.assertIn("Keeping component python", self.install(self.component))
        self.package({"bin/elide": "base"})
        self.assertIn("python", self.install(ok=False))
        self.assertEqual((self.dest / "bin/elide").read_text(), "extended")
        self.install("--only-base")
        self.assertEqual((self.dest / "bin/elide").read_text(), "base")
        self.assertFalse((self.dest / "lib/python").exists())
        self.assertEqual(self.manifest.read_bytes(), b"bin/elide\n")

    @unittest.skipIf(os.name == "nt", "Unix symlinks only")
    def test_component_cannot_follow_staged_link(self):
        self.package({"lib/": ""}, link="../lib", component={"bin/alias/tool": "bad"})
        self.assertIn("component overlay conflict", self.install(self.component, ok=False))
        self.assertFalse(self.dest.exists())

    def test_invalid_previous_inventory(self):
        self.dest.mkdir(mode=0o700)
        outside = self.root / "victim"
        outside.write_text("keep")
        self.package({"tool": "new"})
        for entry in ("../victim", str(outside), "a/../../victim", r"a\..\victim",
                      "ab\0cd", "C:/file", ".elide-manifest"):
            with self.subTest(entry=entry):
                self.manifest.write_text(entry + "\n")
                self.manifest.chmod(0o600)
                self.install(ok=False)
                self.assertEqual(outside.read_text(), "keep")
                self.assertFalse((self.dest / "tool").exists())
                self.assertEqual(self.manifest.read_text(), entry + "\n")

    def test_archive_cannot_supply_manifest(self):
        self.package({".elide-manifest": "foreign"})
        self.install(ok=False)
        self.assertFalse(self.dest.exists())

    def test_linked_manifest_and_owned_directory_are_refused(self):
        self.dest.mkdir(mode=0o700)
        self.package({"updated": "new"})
        keep = self.dest / "keep"
        keep.mkdir(mode=0o700)
        (keep / "file").write_text("keep")
        self.manifest.write_text("keep/file\n")
        self.manifest.chmod(0o600)
        other = self.root / "other"
        os.link(self.manifest, other)
        self.install(ok=False)
        other.unlink()
        self.manifest.write_text("keep\n")
        self.install(ok=False)
        self.assertFalse((self.dest / "updated").exists())
        self.assertEqual((keep / "file").read_text(), "keep")

    def test_failed_verification_leaves_previous_install(self):
        self.package({"tool": "old"})
        self.install()
        self.zip.write_bytes(b"!" + self.zip.read_bytes()[1:])
        self.install(ok=False)
        self.assertEqual((self.dest / "tool").read_text(), "old")
        self.assertEqual(self.manifest.read_bytes(), b"tool\n")

    @unittest.skipUnless(os.name == "nt", "NTFS junctions only")
    def test_existing_windows_junction(self):
        self.dest.mkdir()
        outside = self.root / "outside"
        outside.mkdir()
        victim = outside / "tool"
        victim.write_text("keep")
        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", "bin", r"..\outside"],
                       cwd=self.dest, check=True, capture_output=True)
        self.assertEqual((self.dest / "bin/tool").read_text(), "keep")
        self.manifest.write_text("bin/tool\n")
        self.package({"bin/tool": "new"})
        self.install(ok=False)
        self.assertEqual(victim.read_text(), "keep")

    @unittest.skipIf(os.name == "nt", "Unix symlinks only")
    def test_manifest_and_parent_symlinks(self):
        outside = self.root / "outside"
        outside.mkdir(mode=0o700)
        victim = outside / "tool"
        victim.write_text("keep")
        self.package({"bin/tool": "new"})
        self.dest.symlink_to(outside)
        self.install(ok=False)
        self.assertFalse((outside / "bin").exists())
        self.dest.unlink()
        self.dest.mkdir(mode=0o700)
        self.manifest.symlink_to(victim)
        self.install(ok=False)
        self.assertTrue(self.manifest.is_symlink())
        self.manifest.unlink()
        (self.dest / "bin").symlink_to(outside)
        self.install(ok=False)
        self.manifest.write_text("bin/tool\n")
        self.manifest.chmod(0o600)
        self.package({"another": "new"})
        self.install(ok=False)
        self.assertEqual(victim.read_text(), "keep")
        self.assertTrue((self.dest / "bin").is_symlink())

    @unittest.skipIf(os.name == "nt", "Unix symlinks only")
    def test_managed_symlink_is_replaced_as_a_leaf(self):
        self.package({"bin/tool": "old"}, link="tool")
        self.install()
        self.install()
        alias = self.dest / "bin/alias"
        self.assertTrue(alias.is_symlink())
        self.assertEqual(alias.read_text(), "old")
        self.package({"bin/tool": "new"})
        self.install()
        self.assertFalse(alias.is_symlink())
        self.assertEqual((self.dest / "bin/tool").read_text(), "new")


if __name__ == "__main__":
    unittest.main()
