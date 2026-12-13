"""Refresh the offline gallery with PTY recordings of a trusted local installer.

Run python3 scripts/preview.py [build/elide-install.exe] after building on Unix.
Only replace the capture block after every requested mode succeeds.
"""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import errno
import json
import os
from pathlib import Path
import pty
import re
import select
import subprocess
import tempfile
import termios
import time
import zlib

PAGE = Path(__file__).resolve().parents[1] / "docs/skins.html"
SKINS = ("aurora", "ember", "tide")
MODES = {"truecolor": "emoji", "256": "unicode", "16": "ascii", "plain": "ascii"}
# Rhun repaints its panel by moving up N rows and replacing each entire line.
UP = re.compile(rb"\r?\x1b\[(\d+)A")
CLEAN = re.compile(rb"\x1b\[(?:[02]?K|\?\d+[lh])|\r")


def record(exe, skin, mode):
    with tempfile.TemporaryDirectory() as home:
        env = dict(HOME=home, PATH=os.environ["PATH"], TERM="xterm-256color",
                   LANG="en_US.UTF-8", TERM_PROGRAM="iTerm.app", TERN_TSP="0",
                   RHUN_SKIN=skin, RHUN_GLYPHS=MODES[mode])
        if mode == "plain":
            env["CI"] = "1"
        else:
            env["RHUN_COLOR"] = mode
        data = bytearray()
        times = []
        master, slave = pty.openpty()
        termios.tcsetwinsize(slave, (24, 80))
        start = time.monotonic()
        try:
            with subprocess.Popen(["sh", exe, "--preview"], env=env,
                                  stdin=slave, stdout=slave, stderr=slave) as child:
                os.close(slave)
                try:
                    while True:
                        if time.monotonic() > start + 15:
                            raise TimeoutError("preview took over 15 seconds")
                        if not select.select([master], [], [], 1)[0]:
                            continue
                        try:
                            block = os.read(master, 65536)
                        except OSError as exc:
                            if exc.errno != errno.EIO:
                                raise
                            break
                        if not block:
                            break
                        data.extend(block)
                        times.append((len(data), round(1000 * (time.monotonic() - start))))
                    child.wait(timeout=1)
                except BaseException:
                    child.kill()
                    raise
            if child.returncode:
                raise RuntimeError(data.decode(errors="replace"))
        finally:
            os.close(master)
        if home.encode() in data:
            raise ValueError("unexpected temporary home in recording")
    if mode == "plain" and (b"\x1b" in data or not data.isascii()):
        raise ValueError("agent output was not plain ASCII")
    return frames(data, times)


def frames(data, times):
    """Turn a streamed command into complete screens with their observed timing."""
    result, lines = [], []
    offset = 0
    for up in [*UP.finditer(data), None]:
        end = up.start() if up else len(data)
        text = CLEAN.sub(b"", data[offset:end]).decode().rstrip("\n")
        if re.search(r"\x1b(?!\[[0-9;]*m)", text):
            raise ValueError(f"unexpected terminal escape in {text!r}")
        lines.extend(text.splitlines())
        elapsed = next(ms for count, ms in times if count >= end)
        result.append([elapsed, "\n".join(lines)])
        if up:
            del lines[-(int(up[1]) + 1):]
            offset = up.end()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("installer", type=Path, nargs="?", default=Path("build/elide-install.exe"))
    exe = parser.parse_args().installer.resolve(strict=True)
    with ThreadPoolExecutor(max_workers=5) as pool:
        jobs = {f"{skin}/{mode}": pool.submit(record, exe, skin, mode)
                for skin in SKINS for mode in MODES}
        tapes = {key: job.result() for key, job in jobs.items()}
    for key, tape in tapes.items():
        print(f"{key:20} {len(tape):3} frames in {tape[-1][0]} ms")
        if not key.endswith("plain") and len(tape) < 2:
            raise RuntimeError(f"No animation captured in {key}")
    raw = json.dumps(tapes, separators=(",", ":"), ensure_ascii=False).encode()
    payload = base64.b64encode(zlib.compress(raw, 9)).decode()
    page, replacements = re.subn(r'(?<=id="recordings">)[^<]*', payload, PAGE.read_text())
    if replacements != 1:
        raise RuntimeError("Missing gallery capture block")
    PAGE.write_text(page)


if __name__ == "__main__":
    main()
