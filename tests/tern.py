"""Exercise the native Tern wire adapter in a private pseudo-terminal."""
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import termios
import time
import unittest

INSTALLER = Path("build/elide-install.exe")
HELLO = dict(r="hello", term="tern", v=1, apc=65536,
             kinds=["col", "row", "text", "progress", "spinner"],
             features=["flow", "font", "styles"])
FRAME = re.compile(rb"\x1b_tsp;([a-z]);(.*?)\x1b\\")
DA1 = b"\x1b[?62;52;c"


def session(reply=HELLO, *, preview=True, help_page=False, **extra):
    env = dict(PATH=os.environ["PATH"], HOME=os.environ["HOME"], TERM="xterm-256color",
               LANG="en_US.UTF-8", TERM_PROGRAM="tern", COLORTERM="truecolor", **extra)
    master, slave = pty.openpty()
    try:
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 100, 0, 0))
        before = termios.tcgetattr(slave)
        # An empty archive exercises negotiation and teardown immediately
        # without having to sit through every animated fallback preview.
        args = ["--preview"] if preview else ["--prefix", ".", "--no-path", "--archive", "/dev/null"]
        if help_page:
            args = ["--help"]
        p = subprocess.Popen(["sh", INSTALLER, *args], env=env,
                             stdin=slave, stdout=slave, stderr=slave)
        try:
            until = time.monotonic() + 10
            output, sent = bytearray(), False
            while time.monotonic() < until:
                if select.select([master], [], [], 0.05)[0]:
                    output.extend(os.read(master, 65536))
                    if not sent and b"\x1b[c" in output:
                        sent = True
                        if reply is not None:
                            os.write(master, b"\x1b_tsp;r;" + json.dumps(reply).encode() + b"\x1b\\")
                        os.write(master, DA1)
                elif p.poll() is not None:
                    break
            p.wait(timeout=1)
            after = termios.tcgetattr(slave)
            # macOS sets the transient PENDIN flag on restoring canonical input.
            after[3] &= ~getattr(termios, "PENDIN", 0)
            before[3] &= ~getattr(termios, "PENDIN", 0)
            if p.returncode != (0 if preview else 1) or after != before:
                raise AssertionError("unexpected installer status or terminal mode")
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
        messages = [(verb.decode(), json.loads(body)) for verb, body in FRAME.findall(output)]
        for verb, frame in messages:
            if verb == "f":
                for op in frame["ops"]:
                    if op[0] == "add" and op[1] != op[4]["id"]:
                        raise AssertionError(f"Invalid Tern add operation {op}")
        return messages
    finally:
        os.close(slave)
        os.close(master)


class Tern(unittest.TestCase):
    def test_flow(self):
        messages = session()
        self.assertEqual([v for v, _ in messages[:3]], ["q", "o", "s"])
        self.assertEqual(messages[1][1]["mode"], "flow")
        self.assertIs(messages[1][1]["listen"], False)
        frames = [b for verb, b in messages if verb == "f"]
        self.assertEqual([b["s"] for b in frames], list(range(1, len(frames) + 1)))
        self.assertTrue(any(op[0] == "set" and op[1] == "bar" and
                            0 < (op[2].get("value") or 0) < 1
                            for b in frames for op in b["ops"]))
        self.assertEqual(messages[-1], ("x", {"id": "installer", "keep": True}))

    def test_native_help(self):
        messages = session(dict(HELLO, kinds=["row", "col", "text"]), help_page=True)
        self.assertEqual([v for v, _ in messages[:3]], ["q", "o", "s"])
        self.assertEqual(messages[-1], ("x", {"id": "installer", "keep": True}))
        frames = [body for v, body in messages if v == "f"]
        self.assertEqual([b["s"] for b in frames], list(range(1, len(frames)+1)))
        for flag in ("--plan", "--interactive", "--proxy", "--musl", "--require-attestation"):
            self.assertIn(flag, str(frames))
        self.assertFalse(session(help_page=True, RHUN_AGENT="1"))

    def test_negotiation(self):
        for reply in (None, dict(HELLO, features=[]), dict(HELLO, apc=1023),
                      dict(HELLO, v=2), dict(HELLO, features=[["flow"]]),
                      dict(unrelated=HELLO), dict(HELLO, kinds=["col", "row", "text"])):
            with self.subTest(reply=reply):
                self.assertEqual([v for v, _ in session(reply, preview=False)], ["q"])
        self.assertFalse(session(TERN_TSP="0", preview=False))
        self.assertFalse(session(CODEX_THREAD_ID="agent", preview=False))
        self.assertFalse(session(NO_COLOR="1", preview=False))
        messages = session(preview=False)
        self.assertIn("Failed", str(messages[-2]))
        self.assertEqual(messages[-1][0], "x")


if __name__ == "__main__":
    unittest.main()
