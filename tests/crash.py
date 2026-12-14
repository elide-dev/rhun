"""Exercise crash consent strictly inside a disposable networkless Linux container."""
from pathlib import Path
from tempfile import TemporaryDirectory
import json
import os
import pty
import subprocess
import sys
import termios


def exercise(answer):
    master, slave = pty.openpty()
    termios.tcsetwinsize(slave, (30, 100))
    try:
        with subprocess.Popen(["sh", "/input/crash.exe"], stdin=slave, stdout=slave, stderr=slave,
                              env=dict(TERM="xterm-256color", PATH="/usr/bin:/bin", HOME="/tmp")) as app:
            os.write(master, answer)
            try:
                assert app.wait(timeout=10) == 134
            finally:
                if app.poll() is None:
                    app.kill()
        os.set_blocking(master, False)
        data = os.read(master, 65536).decode()
        assert "Share failure?" in data, data
        reports = [json.loads(line) for line in data.splitlines() if line.startswith("{")]
        if answer == b"y\n":
            record = reports[0]["resourceLogs"][0]["scopeLogs"][0]["logRecords"][0]
            assert len(reports) == 1 and record["severityNumber"] == 17
            assert {"key":"error.type","value":{"stringValue":"crash"}} in record["attributes"]
        else:
            assert not reports
    finally:
        os.close(slave)
        os.close(master)


if sys.argv[1:] == ["--inside"] and Path("/input/crash.exe").exists():
    exercise(b"\n")
    exercise(b"n\n")
    exercise(b"y\n")
    print("Crash supervisor preserved status and required consent")
else:
    cosmo = subprocess.check_output(["mise", "where", "github:jart/cosmopolitan"],text=True).strip()
    with TemporaryDirectory() as tmp:
        obj = Path(tmp) / "crash.o"
        subprocess.run(["sh", "scripts/compile.sh", "crash", obj], check=True)
        subprocess.run([Path(cosmo) / "bin/cosmocc", "-Os", "-D_COSMO_SOURCE", "-Isrc",
                        "tests/crash.c", obj, "src/runtime_abi.c", "src/ui_abi.c",
                        "src/os_abi.c", "-o", Path(tmp) / "crash.exe"], check=True)
        subprocess.run(["docker", "run", "--rm", "--network", "none", "--read-only",
                        "--ulimit", "core=0", "--user", f"{os.getuid()}:{os.getgid()}",
                        "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
                        "--tmpfs", "/tmp:exec,size=128m", "-v", f"{tmp}:/input:ro",
                        "-v", f"{Path(__file__).resolve()}:/check.py:ro",
                        "python:3.13-slim-bookworm", "python", "-I", "/check.py", "--inside"], check=True)
