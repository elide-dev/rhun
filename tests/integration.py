"""Exercise only temporary shell profiles and an in-memory Windows registry."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import zipfile

import test as fixture


@unittest.skipIf(os.name == "nt", "Unix startup files only")
class Profiles(unittest.TestCase):
    def setUp(self):
        fixture.Installer.setUp(self)
        self.home = self.root / "home"
        self.home.mkdir(mode=0o700)
        env = patch.dict(os.environ, HOME=str(self.home), SHELL="/bin/sh",
                         XDG_CONFIG_HOME="", ZDOTDIR="", BASH_ENV="", ENV="")
        env.start()
        self.addCleanup(env.stop)

    def stage(self, *args, ok=True):
        return fixture.run(self.exe, "--small", "--archive", self.zip,
                           "--prefix", self.dest, *args, ok=ok)

    def assert_no_profiles(self):
        self.assertFalse(list(self.home.glob(".ape-*")))
        for name in (".profile", ".bashrc", ".zshrc", ".config"):
            self.assertFalse((self.home / name).exists())

    def launcher(self, mode=0o100755):
        info = zipfile.ZipInfo("bin/elide")
        info.external_attr = mode << 16
        with zipfile.ZipFile(self.zip, "w") as archive:
            archive.writestr(info, "#!/bin/sh\necho fixture\n")
        data = self.zip.read_bytes()
        self.desc.write_text(
            "Elide 2.1 88\nlauncher elide\n"
            f"{fixture.OS} {fixture.ARCH} base small zip {len(data)} "
            f"{hashlib.sha256(data).hexdigest()} https://example.org/a.zip\n")
        fixture.run(fixture.BUILDER, self.desc, self.exe)
        return self.home / ".local/bin/elide"

    def test_launcher_default_plan_and_reinstall(self):
        link = self.launcher()
        os.environ.pop("SHELL")
        plan = self.stage("--plan")
        self.assertIn(str(link), plan)
        self.assertIn(str(self.dest / "bin/elide"), plan)
        self.assertIn(str(self.home / ".profile"), plan)
        self.assertFalse(link.parent.exists())
        self.assert_no_profiles()
        self.assertIn("Start a new shell", self.stage())
        self.assertEqual(link.readlink(), self.dest / "bin/elide")
        self.assertIn(str(link.parent), (self.home / ".profile").read_text())
        self.dest.rename(self.root / "old")
        self.stage()
        self.assertEqual((self.home / ".profile").read_text().count("# User PATH"), 1)

    def test_launcher_already_on_path(self):
        link = self.launcher()
        link.parent.mkdir(parents=True)
        os.environ["PATH"] = f"{link.parent}/:{os.environ['PATH']}"
        self.assertIn("already on PATH", self.stage("--plan"))
        self.assertFalse(link.is_symlink())
        self.assertNotIn("Start a new shell", self.stage())
        self.assertEqual(shutil.which("elide"), f"{link.parent}/elide")
        self.assertTrue(link.samefile(self.dest / "bin/elide"))
        self.assert_no_profiles()

    def test_launcher_conflict_and_opt_out(self):
        link = self.launcher()
        link.parent.mkdir(parents=True)
        link.write_text("owned by another program")
        self.assertIn("--no-path", self.stage(ok=False))
        self.assertEqual(link.read_text(), "owned by another program")
        link.unlink()
        link.symlink_to("/not/the/launcher")
        self.stage(ok=False)
        self.stage("--add-path", "--no-path", ok=False)
        self.assertFalse(self.dest.exists())
        self.stage("--no-path")
        self.assertTrue((self.dest / "bin/elide").is_file())
        self.assertEqual(link.readlink(), Path("/not/the/launcher"))
        self.assert_no_profiles()

    def test_launcher_unsafe_parent(self):
        link = self.launcher()
        (self.home / ".local").symlink_to(self.root)
        self.stage(ok=False)
        self.assertFalse(link.parent.exists())
        self.assertFalse(self.dest.exists())
        self.assert_no_profiles()

    def test_launcher_requires_executable(self):
        link = self.launcher(mode=0o100644)
        self.stage(ok=False)
        self.assertFalse(link.parent.exists())
        self.assertFalse(self.dest.exists())
        self.assert_no_profiles()

    def test_legacy_detection_keeps_unmanaged_installs(self):
        self.launcher()
        (self.home / ".elide/bin").mkdir(parents=True)
        classic = self.home / "elide/elide"
        classic.parent.mkdir()
        classic.write_text(f"#!/bin/sh\ntouch '{self.root}/ran'\n")
        classic.chmod(0o755)
        os.environ["PATH"] = f"{classic.parent}:{os.environ['PATH']}"
        output = self.stage("--no-path")
        for text in ("Legacy Elide", "Classic Elide", "Already on PATH"):
            self.assertIn(text, output)
        self.assertTrue(classic.is_file())
        self.assertTrue((self.home / ".elide/bin").is_dir())
        self.assertFalse((self.root / "ran").exists())

    def test_opt_in_and_plan(self):
        fixture.Installer.package(self, "bin/example")
        self.stage("--register", ok=False)
        self.stage("--shell", "bash", ok=False)
        self.stage("--add-path", "--shell", "unknown", ok=False)
        plan = self.stage("--add-path", "--plan")
        self.assertIn(str(self.home / ".profile"), plan)
        self.assertIn(str(self.dest / "bin"), plan)
        self.stage("--add-path", "--shell", "fish", "--plan")
        self.assertFalse(self.dest.exists())
        self.stage()
        self.assert_no_profiles()

    def test_unverified_archive_never_edits_profile(self):
        fixture.Installer.package(self, "bin/example")
        data = bytearray(self.zip.read_bytes())
        data[0] ^= 1
        self.zip.write_bytes(data)
        self.assertIn("SHA-256 mismatch", self.stage("--add-path", ok=False))
        self.assertFalse(self.dest.exists())
        self.assert_no_profiles()

    def test_preserve_profile_and_quote_path(self):
        fixture.Installer.package(self, "bin/example")
        self.dest = self.root / "dir ' $(touch injected) [$HOME]*"
        profile = self.home / ".profile"
        original = "# keep this comment"
        profile.write_text(original)
        self.stage("--add-path")
        contents = profile.read_text()
        self.assertTrue(contents.startswith(original))
        self.assertEqual(contents.count("# User PATH"), 1)
        self.dest.rename(self.root / "old")
        self.stage("--add-path")
        self.assertEqual(profile.read_text(), contents)
        env = dict(os.environ, PATH="/usr/bin:/bin")
        output = subprocess.check_output(
            ["sh", "-c", '. "$HOME/.profile"; . "$HOME/.profile"; printf %s "$PATH"'],
            cwd=self.home, env=env, text=True)
        self.assertEqual(output, f"{env['PATH']}:{self.dest}/bin")
        self.assertFalse((self.home / "injected").exists())

    def test_shell_locations(self):
        fixture.Installer.package(self, "bin/example")
        os.environ["ZDOTDIR"] = str(self.home / "dot")
        (self.home / "dot").mkdir(mode=0o700)
        for shell, name in (("bash", ".bashrc"), ("zsh", "dot/.zshrc"),
                            ("fish", ".config/fish/config.fish")):
            self.dest = self.root / shell
            self.stage("--add-path", "--shell", shell)
            self.assertIn(str(self.dest / "bin"), (self.home / name).read_text())
        os.environ["XDG_CONFIG_HOME"] = str(self.home)
        self.dest = self.root / "fish-alt"
        self.stage("--add-path", "--shell", "fish")
        self.assertTrue((self.home / "fish/config.fish").is_file())

    def test_unsafe_inputs_do_not_publish(self):
        fixture.Installer.package(self, "bin/example")
        self.dest = self.root / "unsafe:component"
        self.stage("--add-path", ok=False)
        self.assertFalse(self.dest.exists())
        self.dest = self.root / "dest"
        target = self.root / "other"
        target.write_text("leave alone")
        profile = self.home / ".profile"
        profile.symlink_to(target)
        self.stage("--add-path", ok=False)
        profile.unlink()
        os.link(target, profile)
        self.stage("--add-path", ok=False)
        self.assertEqual(target.read_text(), "leave alone")
        profile.unlink()
        profile.write_bytes(b"binary\0profile")
        self.stage("--add-path", ok=False)
        (self.home / ".config").symlink_to(self.root)
        self.stage("--add-path", "--shell", "fish", ok=False)
        self.assertFalse(self.dest.exists())
        self.assertFalse((self.root / "fish").exists())

    def test_failure_without_bin_keeps_files(self):
        fixture.Installer.package(self, "tool")
        self.assertIn("bin directory", self.stage("--add-path", ok=False))
        self.assertTrue((self.dest / "tool").exists())
        self.assert_no_profiles()

    def test_unsafe_or_full_profile_is_not_modified(self):
        fixture.Installer.package(self, "bin/example")
        profile = self.home / ".profile"
        for size, mode in [(8, 0o622), (1 << 20, 0o600), ((1 << 20) + 1, 0o600)]:
            with self.subTest(size=size, mode=mode):
                original = b"#" * size
                profile.write_bytes(original)
                profile.chmod(mode)
                self.stage("--add-path", ok=False)
                self.assertFalse(self.dest.exists())
                self.assertEqual(profile.read_bytes(), original)


class Registry(unittest.TestCase):
    def test_mock_windows(self):
        cosmo = "cosmocc"
        if shutil.which("mise"):
            root = subprocess.check_output(
                ["mise", "where", "github:jart/cosmopolitan"], text=True).strip()
            cosmo = Path(root) / "bin/cosmocc"
        with TemporaryDirectory() as temp:
            exe = Path(temp) / "registry.exe"
            obj = Path(temp) / "registry.o"
            subprocess.run(["sh", "scripts/compile.sh", "registry", obj], check=True)
            subprocess.run([cosmo, "-Os", "-D_COSMO_SOURCE", "-DRHUN_REGISTRY_TEST",
                            "-Isrc", "tests/registry.c", obj, "src/runtime_abi.c",
                            "src/os_abi.c", "-o", exe], check=True)
            fixture.run(exe)


if __name__ == "__main__":
    unittest.main()
