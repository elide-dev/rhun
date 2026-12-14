"""Exercise only temporary shell profiles and an in-memory Windows registry."""
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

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
