"""Observe real installer output through a PTY, including CI with a real TTY."""
import errno
import hashlib
import os
from pathlib import Path
import pty
import re
import select
import subprocess
import termios
import time
import unittest
import zipfile
from tempfile import TemporaryDirectory

from test import OS, ARCH, BUILDER, run


def terminal(exe, args, env, size=(24, 80), redirect=None, answers=b"", ok=True):
    master, slave = pty.openpty()
    termios.tcsetwinsize(slave, size)
    defaults = dict(PATH=os.environ["PATH"], HOME=os.environ["HOME"],
                    TERM="xterm-256color", LANG="en_US.UTF-8")
    try:
        streams = [slave, slave, slave]
        if redirect is not None:
            streams[redirect] = subprocess.PIPE
        p = subprocess.Popen(["sh", exe, *args], stdin=streams[0], stdout=streams[1],
                             stderr=streams[2], env=defaults | env)
        if answers:
            os.write(master, answers)
        os.close(slave)
        data = bytearray()
        try:
            deadline = time.monotonic() + 12
            while select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError as error:
                    if error.errno != errno.EIO:
                        raise
                    break
                if not chunk:
                    break
                data.extend(chunk)
            stdout, stderr = p.communicate(timeout=2)
            data.extend(stdout or b"")
            data.extend(stderr or b"")
            if (p.returncode == 0) != ok:
                raise AssertionError(data[-400:])
            return bytes(data)
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
    finally:
        os.close(master)


class Output(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.archive = cls.root / "local.zip"
        with zipfile.ZipFile(cls.archive, "w") as z:
            z.writestr("file", "package")
        data = cls.archive.read_bytes()
        desc = cls.root / "release"
        cls.exe = cls.root / "install.exe"
        desc.write_text("Test 1.0 39 tide #ABCDEF #0099EE #FFFF00\n"
                        f"{OS} {ARCH} base default zip {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} https://example.invalid/local.zip\n")
        run(BUILDER, desc, cls.exe)

    def install(self, env, *args, **options):
        with TemporaryDirectory() as tmp:
            dest = Path(tmp) / "app"
            output = terminal(self.exe, ["--prefix", dest, "--archive", self.archive, *args],
                              env, **options)
            self.assertEqual((dest / "file").read_text(), "package")
            return output

    def plain(self, data):
        self.assertTrue(data.isascii())
        self.assertNotIn(b"\x1b", data)
        self.assertNotIn(b"\r", data.replace(b"\r\n", b""))

    def test_plain_has_priority(self):
        # No Tern hello, decorations or progress redraws on any of these paths.
        override = dict(TERM_PROGRAM="tern", RHUN_COLOR="truecolor", RHUN_GLYPHS="emoji")
        for name in ("CODEX_THREAD_ID", "CLAUDECODE", "CURSOR_AGENT", "GITHUB_ACTIONS",
                     "CI", "AI_AGENT", "RHUN_AGENT", "NO_COLOR"):
            with self.subTest(name=name):
                self.plain(self.install(override | {name: "1"}))
        self.plain(self.install(override, "--plain"))
        self.plain(self.install(override, redirect=1))
        self.plain(self.install(override, redirect=2))
        self.plain(self.install(override | {"TERM": "dumb"}))
        self.plain(self.install({"TERM": "unrecognized"}))
        self.plain(self.install({"NO_COLOR": ""}))
        self.plain(self.install({"RHUN_MOTION": "off"}))
        self.plain(self.install({}, size=(20, 20)))
        self.plain(terminal(self.exe, ["--plan"], override))

    def test_independent_fallbacks(self):
        modern = {"TERM_PROGRAM": "iTerm.app"}
        rich = self.install(modern)
        self.assertIn(b"38;2;0;153;238m", rich)
        self.assertIn("🌊".encode(), rich)
        self.assertIn(b"Read", rich)
        self.assertNotIn(b"Download", rich)
        self.assertIn("🔥".encode(), self.install(modern, "--skin", "ember"))
        self.assertIn("💫".encode(), self.install(modern | {"RHUN_SKIN": "aurora"}))
        self.assertNotIn("🌊".encode(), self.install(modern | {"NO_EMOJI": "1"}))
        indexed = self.install({})
        self.assertIn(b"38;5;", indexed)
        self.assertNotIn(b"38;2;", indexed)
        self.assertIn("≈".encode(), indexed)
        self.assertNotIn("🌊".encode(), indexed)
        ascii_rgb = self.install(modern | {"LC_ALL": "C"})
        self.assertTrue(ascii_rgb.isascii())
        self.assertIn(b"38;2;", ascii_rgb)
        basic = self.install({"TERM": "linux"})
        self.assertTrue(basic.isascii())
        self.assertRegex(basic, rb"\x1b\[[39][0-7]m")
        self.assertNotIn(b"38;", basic)

    def test_custom_renderer(self):
        from transport import fixture_builder

        with TemporaryDirectory(dir=BUILDER.parent) as tmp:
            root = Path(tmp)
            (root / "ca.pem").symlink_to(BUILDER.parent / "ca.pem")
            example = BUILDER.parent.parent / "examples/pulse.zig"
            builder = fixture_builder(root, f"TUI={example}")
            custom = root / "custom.exe"
            run(builder, self.root / "release", custom)
            def render(**kwargs):
                with TemporaryDirectory() as work:
                    args = ["--prefix", Path(work) / "test", "--archive", self.archive]
                    return terminal(custom, args, {}, **kwargs)
            output = render()
            self.assertIn(b"Step  Read", output)
            self.assertIn("◆".encode(), output)
            self.assertNotIn(b"Step  Read", render(size=(10, 30)))
            self.plain(render(redirect=1))

    def test_single_meter(self):
        for width in (54, 80, 120):
            data = self.install({"RHUN_GLYPHS": "ascii"}, size=(15, width))
            frames = data.split(b"\x1b[5A")
            self.assertGreater(len(frames), 2)
            for frame in frames[1:-1]:
                rows = re.sub(rb"\x1b\[[0-9;]*[mK]", b"", frame).replace(b"\r", b"").splitlines()
                self.assertEqual(len(rows), 6)
                self.assertLess(max(map(len, rows)), width)
                self.assertRegex(rows[4], rb"^(Read|Verify|Extract|Install) +[=-]+ +[0-9]+%$")
                self.assertIn(b"Unsigned development build", rows[2])
                self.assertNotIn(b"OpenPGP verified", frame)

    def test_compact_and_preview(self):
        compact = self.install({"RHUN_GLYPHS": "ascii"}, size=(12, 30))
        self.assertNotIn(b"\x1b[5A", compact)
        self.assertIn(b"100%", compact)
        for frame in compact.split(b"\x1b[2K")[1:]:
            self.assertLess(len(re.sub(rb"\x1b\[[0-9;]*m", b"", frame.split(b"\r")[0])), 30)
        dest = self.root / "must-not-exist"
        demo = terminal(self.exe, ["--preview", "--prefix", dest], {"CI": "1"})
        self.plain(demo)
        self.assertIn(b"Preview complete", demo)
        self.assertFalse(dest.exists())

    def test_reject_untrusted_styling(self):
        source = self.root / "release"
        malformed = self.root / "invalid.rhun"
        for skin in ("tide #eeeeee", "unrecognized", "ember #ff0000 #00zz00 #000000",
                     "aurora\x1b[31m", "tide #ffffff #ffffff #ffffff extra"):
            malformed.write_text("Test 1 39 " + skin + "\n" + source.read_text().splitlines()[1])
            run(BUILDER, malformed, self.root / "bad.exe", ok=False)
        run(self.exe, "--preview", "--skin", "bad", ok=False)


if __name__ == "__main__":
    unittest.main()
