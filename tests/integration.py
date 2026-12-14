"""Exercise only temporary shell profiles and an in-memory Windows registry."""
import json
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


@unittest.skipIf(os.name == "nt", "Unix links only")
class DefaultPath(Profiles):
    """Releases with `path on`: a link in ~/.local/bin first, then the profile."""

    def release(self, *files, directives="path on\n"):
        self.exe.unlink(missing_ok=True)
        fixture.Installer.package(self, *files)
        self.desc.write_text("Example 2.1 88\n" + directives + self.row)
        self.exe.unlink()
        fixture.run(fixture.BUILDER, self.desc, self.exe)

    def setUp(self):
        super().setUp()
        self.release("bin/example", "lib/data")
        self.bin = self.home / ".local/bin"
        self.bin.mkdir(parents=True, mode=0o700)
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        self.link = self.bin / "example"

    def plan(self, *args):
        return json.loads(subprocess.check_output(
            ["sh", self.exe, "--small", "--prefix", self.dest, "--plan", "--json", *args], stderr=subprocess.DEVNULL))

    def test_link_by_default_and_opt_out(self):
        plan = self.plan()
        self.assertTrue(plan["add_path"])
        self.assertEqual(plan["path_link"], str(self.link))
        self.assertEqual(plan["integration"], f"Link {self.link} to {self.dest}/bin/example")
        self.assertIn("--no-path", fixture.run(self.exe, "--help"))
        self.stage("--add-path", "--no-path", ok=False)
        self.assertIn(f"Linked {self.link}", self.stage())
        self.assertEqual(os.readlink(self.link), f"{self.dest}/bin/example")
        self.assert_no_profiles()
        self.assertIn("Keep the existing link", self.plan()["integration"])
        self.dest.rename(self.root / "first")
        self.link.unlink()
        plan = self.plan("--no-path")
        self.assertEqual((plan["add_path"], plan["path_link"]), (False, None))
        self.stage("--no-path")
        self.assertFalse(self.link.exists() or self.link.is_symlink())
        self.assert_no_profiles()

    def test_profile_fallback(self):
        cases = {
            "not on PATH": lambda: os.environ.update(PATH="/usr/bin:/bin"),
            "group writable": lambda: self.bin.chmod(0o770),
            "symlinked": lambda: (self.bin.rmdir(), self.bin.symlink_to(self.root)),
            "missing": lambda: self.bin.rmdir(),
        }
        for name, change in cases.items():
            with self.subTest(case=name):
                saved = os.environ["PATH"]
                change()
                try:
                    plan = self.plan()
                    self.assertIsNone(plan["path_link"])
                    self.assertEqual(plan["integration"], f"Append {self.dest}/bin to PATH in {self.home}/.profile")
                finally:
                    os.environ["PATH"] = saved
                    if self.bin.is_symlink():
                        self.bin.unlink()
                    if not self.bin.exists():
                        self.bin.mkdir(mode=0o700)
                    self.bin.chmod(0o700)
        self.assertIsNone(self.plan("--shell", "bash")["path_link"])
        self.stage("--shell", "bash")
        self.assertIn(str(self.dest / "bin"), (self.home / ".bashrc").read_text())
        self.assertEqual(list(self.bin.iterdir()), [])

    def test_conflicts_and_replacement(self):
        self.link.write_text("someone else's tool")
        self.assertIn("refusing to replace", self.stage(ok=False))
        self.assertFalse(self.dest.exists())
        self.link.unlink()
        self.link.symlink_to("/usr/bin/true")
        self.stage(ok=False)
        self.assertEqual(os.readlink(self.link), "/usr/bin/true")
        self.link.unlink()
        self.link.symlink_to("/opt/older/bin/example")
        self.assertIn("Replace the link", self.plan()["integration"])
        self.stage()
        self.assertEqual(os.readlink(self.link), f"{self.dest}/bin/example")
        self.assertEqual(sorted(p.name for p in self.bin.iterdir()), ["example"])

    def test_launcher_missing_keeps_files(self):
        self.release("bin/other")
        self.assertIn("launcher in the package", self.stage(ok=False))
        self.assertTrue((self.dest / "bin/other").exists())
        self.assertFalse(self.link.is_symlink())

    def test_existing_releases_still_append(self):
        self.release("bin/example", directives="")
        self.assertIsNone(self.plan("--add-path")["path_link"])
        self.assertFalse(self.plan()["add_path"])
        self.stage("--add-path")
        self.assertIn(str(self.dest / "bin"), (self.home / ".profile").read_text())
        self.assertEqual(list(self.bin.iterdir()), [])

    # The inherited profile cases run against the release without `path on`.
    test_opt_in_and_plan = test_unverified_archive_never_edits_profile = None
    test_preserve_profile_and_quote_path = test_shell_locations = None
    test_unsafe_inputs_do_not_publish = test_failure_without_bin_keeps_files = None
    test_unsafe_or_full_profile_is_not_modified = None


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
