"""Cold signed Elide installs from an identical, pinned TLS fixture on one runner."""
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile
import time

from native_descriptor import signing_key
from test import ARCH, OS, BUILDER, run
from transport import Handler, certificates, fixture_builder, serve

SOURCE = Path("examples/elide.rhun")
MIB = 1 << 20


def assets(path):
    """Fetch once outside the timed region. Never run downloaded code."""
    lines = SOURCE.read_text().splitlines()
    version = lines[0].split()[1]
    result = {}
    for line in lines:
        row = line.removeprefix("component python ").split()
        if row[:4] != [OS, ARCH, "base", "default"] or row[-4] != "zip" or "musl" in row:
            continue
        size, sha, url = row[-3:]
        name = url.rsplit("/", 1)[1]
        cached = BUILDER.parent / "assets" / version / name
        archive = cached if cached.is_file() else path / name
        if not archive.exists():
            subprocess.run(["curl", "-q", "--proto", "=https", "-fsSL", "--retry", "3",
                            "--output", archive, url], check=True)
        with archive.open("rb") as f:
            assert archive.stat().st_size == int(size) and hashlib.file_digest(f, "sha256").hexdigest() == sha
        result["/assets/" + name] = archive
    assert len(result) == 2
    return result


class Origin(Handler):
    def do_GET(self):
        # Hold per-archive bandwidth constant, even with parallel range reads.
        path = self.server.archives[self.path]
        size = path.stat().st_size
        lo, hi = 0, size - 1
        ranged = self.headers.get("Range")
        if ranged:
            lo, hi = map(int, ranged.removeprefix("bytes=").split("-"))
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {lo}-{hi}/{size}")
        else:
            self.send_response(200)
        remaining = hi + 1 - lo
        self.send_header("Content-Length", str(remaining))
        self.end_headers()
        # An equal-size range receives the matching fraction of 128 MiB/s.
        rate = (128 * MIB) * remaining / size
        start = time.monotonic()
        sent = 0
        with path.open("rb") as f:
            f.seek(lo)
            while sent < remaining:
                chunk = f.read(min(256 << 10, remaining - sent))
                if not chunk:
                    raise EOFError
                sent += len(chunk)
                time.sleep(max(0, sent / rate - (time.monotonic() - start)))
                self.wfile.write(chunk)


def disk(root):
    total = 0
    try:
        with os.scandir(root) as entries:
            for entry in entries:
                try:
                    total += entry.stat(follow_symlinks=False).st_blocks * 512
                    if entry.is_dir(follow_symlinks=False):
                        total += disk(entry.path)
                except FileNotFoundError:
                    pass  # Staging trees move on publication.
    except FileNotFoundError:
        pass
    return total


def measure(app, python, jobs):
    with tempfile.TemporaryDirectory(dir=app.parent) as tmp:
        root = Path(tmp)
        cmd = ["sh", app, "--prefix", root / "out", "--jobs", str(jobs), "--no-path",
               "--no-proxy", "--require-attestation", "--no-telemetry", "--events=jsonl",
               "--installer-format=zip", "--trace"]
        if python:
            cmd.append("--with-python")
        if hasattr(os, "sched_getaffinity"):
            cores = sorted(os.sched_getaffinity(0))[:2]
            cmd = ["taskset", "-c", ",".join(map(str, cores)), *cmd]
        with tempfile.TemporaryFile() as events, tempfile.TemporaryFile() as log:
            before = time.monotonic()
            p = subprocess.Popen(cmd, stdout=events, stderr=log, env=dict(os.environ, TMPDIR=tmp))
            peak = 0
            while True:
                pid, status, usage = os.wait4(p.pid, os.WNOHANG)
                if pid:
                    break
                peak = max(peak, disk(root))
                time.sleep(.025)
            seconds = time.monotonic() - before
            p.returncode = os.waitstatus_to_exitcode(status)
            log.seek(0)
            raw = log.read().decode()
            assert p.returncode == 0, raw
            events.seek(0)
            rows = [json.loads(line) for line in events]
        assert rows[-1]["ok"] and (root / "out/bin/elide").is_file()
        downloads = [r for r in rows if r["phase"] == "download" and r["event"] == "complete"]
        assert len(downloads) == 1 + python
        overlap = min(r["elapsed_ms"] for r in downloads) - max(
            r["elapsed_ms"] - r["duration_ms"] for r in downloads)
        return dict(seconds=seconds, rss_mib=usage.ru_maxrss / (1024 if OS == "linux" else MIB),
                    disk_mib=max(peak, disk(root)) / MIB, overlap_ms=max(0, overlap) if python else 0,
                    events=rows, trace=raw.splitlines())


def main():
    rounds = int(os.environ.get("RHUN_BENCH_ROUNDS", 7))
    with tempfile.TemporaryDirectory(dir=BUILDER.parent) as tmp:
        root = Path(tmp)
        archives = assets(root)
        certificates(root)
        with serve(root, handler=Origin, archives=archives) as server, signing_key(root) as (key, sign):
            desc = root / "release"
            run(BUILDER, "--cdn", server.url, "-", SOURCE, desc)
            apps = {}
            for serial in (False, True):
                tree = root / ("serial" if serial else "normal")
                tree.mkdir()
                (tree / "ca.pem").symlink_to(root / "ca.pem")
                # Disable only component lookahead in a disposable comparison
                # build. Range requests, extraction budget and checks stay on.
                builder = fixture_builder(tree, serial=serial)
                prepared, app = tree / "elide.run", tree / "setup.exe"
                run(builder, "--prepare", key, desc, prepared)
                run(builder, "--seal", key, prepared, sign(prepared), app)
                run(builder, "--verify", key, app)
                apps[serial] = app
            cases = [("Base, 1 job", False, False, 1), ("Base, 2 jobs", False, False, 2),
                     ("Python, serial, 1 job", True, False, 1),
                     ("Python, serial, 2 jobs", True, True, 2),
                     ("Python, concurrent, 2 jobs", True, False, 2)]
            results = {name: [] for name, *_ in cases}
            for i in range(rounds):
                for name, python, serial, jobs in cases[i % len(cases):] + cases[:i % len(cases)]:
                    row = measure(apps[serial], python, jobs)
                    print(name, round(row["seconds"], 3), row["overlap_ms"], flush=True)
                    assert (row["overlap_ms"] > 0) == (python and jobs > 1 and not serial)
                    results[name].append(row)
    out = Path("build/component-benchmark")
    out.mkdir(exist_ok=True)
    (out / "results.json").write_text(json.dumps(results, indent=2))
    summary = [f"### Cold signed Elide ZIP installation on {platform.machine()}",
               "", f"{rounds} rounds per case, two installer CPUs, local TLS 1.3 at 128 MiB/s per archive.",
               "Python includes the base. Peak disk samples the private installation directory every 25 ms.",
               "", "| Case | Median | p95 | Max RSS | Peak disk |",
               "| --- | ---: | ---: | ---: | ---: |"]
    for name, rows in results.items():
        times = sorted(r["seconds"] for r in rows)
        rss = max(r["rss_mib"] for r in rows)
        space = max(r["disk_mib"] for r in rows)
        summary.append(f"| {name} | {statistics.median(times):.2f} s | {times[math.ceil(.95*rounds)-1]:.2f} s "
                       f"| {rss:.0f} MiB | {space:.0f} MiB |")
    text = "\n".join(summary) + "\n"
    print(text)
    (out / "summary.md").write_text(text)


if __name__ == "__main__":
    main()
