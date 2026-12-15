"""Cold, offline signed installs. Run from the repository root after building Rhun."""
import argparse
from dataclasses import dataclass
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import resource
import statistics
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import time
import zipfile

from native_descriptor import signing_key
from standalone import loader_path
from test import ARCH, BUILDER, OS, run

REFERENCE_SHA256 = "045071e7caf607c439628c8620c4afe554f03a75eca9ddf15e894cfd0b8d0a44"
OUTPUT = Path("build/hash-benchmark")
MIB = 1 << 20


def sha256(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def content(name):
    # Each 16 KiB record repeats its first 4 KiB within the DEFLATE window.
    raw = hashlib.shake_256(name.encode()).digest(768 * 1024)
    return b"".join(raw[j:j + 12288] + raw[j:j + 4096] for j in range(0, len(raw), 12288))


def fixtures(root, mib):
    """Identical base files in both codecs. The component replaces one regular file."""
    paths = {"zip": root / "bundle.zip", "tzst": root / "bundle.tar.zst", "python": root / "python.zip"}
    plain = root / "bundle.tar"
    base, extra = {}, {}
    with zipfile.ZipFile(paths["zip"], "w") as z, tarfile.open(plain, "w", format=tarfile.USTAR_FORMAT) as tar:
        for i in range(mib):
            name = f"data/part-{i:04d}"
            body = content(name)
            base[name] = hashlib.sha256(body).hexdigest()
            info = tarfile.TarInfo(name)
            info.size = len(body)
            tar.addfile(info, BytesIO(body))
            z.writestr(zipfile.ZipInfo(name), body, compress_type=zipfile.ZIP_DEFLATED, compresslevel=1)
    subprocess.run(["zstd", "-q", "-T1", "-3", plain, "-o", paths["tzst"]], check=True)
    plain.unlink()
    with zipfile.ZipFile(paths["python"], "w") as z:
        for i in range(max(2, 2 * mib // 3)):
            name = f"data/python-{i:04d}" if i else "data/part-0000"
            body = content("python/" + name)
            extra[name] = hashlib.sha256(body).hexdigest()
            z.writestr(zipfile.ZipInfo(name), body, compress_type=zipfile.ZIP_DEFLATED, compresslevel=1)
    return paths, base, extra


@dataclass(frozen=True)
class Case:
    label: str
    installer: Path
    archive: Path
    reference: bool
    jobs: int = 1
    component: Path | None = None


def row(path, fmt, count, digest):
    return (f"{OS} {ARCH} base default {fmt} {path.stat().st_size} {digest} "
            f"https://example.invalid/{path.name}\ncontents {count} {count * MIB} data\n")


def signed_app(root, builder, key, sign, name, rows):
    tree = root / name
    tree.mkdir()
    desc, prepared, app = tree / "input", tree / "release.run", tree / "installer.exe"
    desc.write_text("Benchmark 1 39\n" + rows)
    run(builder, "--prepare", key, desc, prepared)
    if not prepared.read_bytes().endswith(desc.read_bytes()):
        raise ValueError("Prepared descriptor changed the signed archive rows")
    run(builder, "--seal", key, prepared, sign(prepared), app)
    run(builder, "--verify", key, app)
    return app


def union(*intervals):
    """Elapsed milliseconds covered by at least one operation."""
    covered = last = 0
    for start, end in sorted(intervals):
        covered += max(0, end - max(last, start))
        last = max(last, end)
    return covered


def timings(events, case):
    if events[-1]["event"] != "result" or not events[-1]["ok"] or any(e["phase"] == "download" for e in events):
        raise ValueError("Expected a successful local install")

    def interval(component, phase, size=None):
        matches = [e for e in events if e["component"] == component and e["phase"] == phase]
        start, = [e for e in matches if e["event"] == "start"]
        end, = [e for e in matches if e["event"] == "complete"]
        if start["op_id"] != end["op_id"] or end["elapsed_ms"] - start["elapsed_ms"] != end["duration_ms"]:
            raise ValueError(f"Inconsistent {component} {phase} interval")
        if size is not None and (end["bytes"] != size or end["total"] != size):
            raise ValueError(f"Wrong {component} {phase} byte count")
        return start["elapsed_ms"], end["elapsed_ms"]

    def archive(component, path):
        size = path.stat().st_size
        read = interval(component, "read", size)
        verify = interval(component, "verify", size)
        extract = interval(component, "extract")
        if extract[0] < max(read[1], verify[1]):
            raise ValueError("Extraction began before verification completed")
        return read, verify, extract

    read, verify, extract = archive("base", case.archive)
    metrics = dict(read_ms=union(read), verify_ms=union(verify), read_verify_ms=union(read, verify),
                   overlap_ms=union(read) + union(verify) - union(read, verify), extract_ms=union(extract))
    if not case.reference:
        verified = [e for e in events if e["event"] == "complete" and e["phase"] == "verify"]
        metrics["hash_ms"] = sum(e["hash_us"] for e in verified) / 1000
        for phase in ("stage", "publish", "cleanup"):
            metrics[phase + "_ms"] = union(interval("", phase))
    if case.component:
        r, v, x = archive("python", case.component)
        metrics.update(python_input_ms=union(r, v), python_extract_ms=union(x),
                       base_input_overlap_ms=union(read, verify) + union(r, v) - union(read, verify, r, v),
                       base_extract_overlap_ms=union(extract) + union(r, v) - union(extract, r, v),
                       overlay_ms=union(interval("python", "overlay")))
    return metrics


def measure(case, files, tools):
    with TemporaryDirectory(dir=case.installer.parent) as tmp:
        out = Path(tmp) / "out"
        cmd = ["sh", case.installer, "--archive", case.archive, "--prefix", out, "--jobs", str(case.jobs),
               "--no-path", "--no-proxy", "--no-telemetry", "--trace", "--events=jsonl"]
        if case.component:
            cmd.append(f"--with-python={case.component}")
        env = dict(HOME=tmp, TMPDIR=tmp, PATH=tools, CI="true")
        # Request eviction of clean input pages without changing system caches.
        if OS == "linux":
            for path in (case.installer, case.archive, case.component):
                if path:
                    with path.open("rb") as f:
                        os.fsync(f.fileno())
                        os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        before = resource.getrusage(resource.RUSAGE_CHILDREN)
        started = time.perf_counter()
        p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=120)
        elapsed = time.perf_counter() - started
        after = resource.getrusage(resource.RUSAGE_CHILDREN)
        if p.returncode:
            raise RuntimeError(p.stderr)
        events = [json.loads(line) for line in p.stdout.splitlines()]
        phases = timings(events, case)
        trace = p.stderr.splitlines()
        # The pinned 0.8 stage uses Mbed TLS and predates backend tracing.
        backend = "Mbed TLS (0.8)"
        if not case.reference:
            backend, = {line.split(" | backend ", 1)[1] for line in trace if " | backend " in line}
        # Check every installed file after the timer, including the replacement.
        installed = {"data/" + f.name: sha256(f) for f in (out / "data").iterdir()}
        if installed != files:
            raise ValueError("Installed tree differs from the original fixture")
        user = 1000 * (after.ru_utime - before.ru_utime)
        system = 1000 * (after.ru_stime - before.ru_stime)
        return dict(elapsed_ms=elapsed * 1000, cpu_ms=user + system, user_ms=user, system_ms=system,
                    **phases, backend=backend, events=events, trace=trace)


def report(metadata, results):
    lines = [f"## Cold local installs on {OS}-{ARCH}", "",
             f"Each case ran {metadata['rounds']} times. Values are medians in milliseconds. "
             "CPU includes user and system time for the full installer invocation.", ""]
    for fmt, label in (("zip", "Base ZIP"), ("tzst", "Base tar.zst"), ("python", "Python ZIP")):
        data = metadata["archives"][fmt]
        lines.append(f"- {label} has {data['bytes']:,} compressed bytes and expands to {data['mib']} MiB.")

    def table(component, fields):
        lines.extend(["", "| Case | Backend | " + " | ".join(fields.values()) + " |",
                      "|---|---|" + "---:|" * len(fields)])
        for case, rows in results.items():
            if bool(case.component) != component:
                continue
            backend, = {row["backend"] for row in rows}
            times = [f"{statistics.median(row[k] for row in rows):.1f}" if k in rows[0] else "—" for k in fields]
            lines.append(f"| {case.label} | {backend} | " + " | ".join(times) + " |")

    lines.extend(["", "### One archive, one job"])
    table(False, dict(elapsed_ms="Elapsed", cpu_ms="CPU", read_ms="Read", verify_ms="Verify",
                      overlap_ms="Overlap", read_verify_ms="Read ∪ verify", hash_ms="Hash", extract_ms="Extract"))
    lines.extend(["", "Read and verify are elapsed intervals. Their union counts concurrent time once. "
                  "Hash measures time inside the hash implementation.", "", "### Base ZIP and Python ZIP with SHA-256"])
    table(True, dict(elapsed_ms="Elapsed", cpu_ms="CPU", python_input_ms="Python input",
                     base_input_overlap_ms="During base input", base_extract_overlap_ms="During base extract",
                     overlay_ms="Overlay", stage_ms="Stage", publish_ms="Publish", cleanup_ms="Cleanup"))
    lines.extend(["", "Input covers reading and verification. Overlap columns show how much Python input work "
                  "coincided with base input or extraction. Dashes indicate fields unavailable in 0.8.",
                  "", "Each run starts a new process with empty staging and installation directories. "
                  "Linux requests input page eviction with POSIX_FADV_DONTNEED. Eviction is advisory.",
                  "", "All cases use the same disposable OpenPGP key and verify the signed size, digest and inventory. "
                  "Archive generation, signing and independent output checks are outside timing."])
    OUTPUT.mkdir(exist_ok=True)
    (OUTPUT / "summary.md").write_text("\n".join(lines) + "\n")
    data = dict(metadata=metadata, cases={case.label: rows for case, rows in results.items()})
    (OUTPUT / "measurements.json").write_text(json.dumps(data, indent=2) + "\n")
    print("\n".join(lines))


def benchmark(candidate, reference, mib, rounds):
    if os.environ.get("EXPECTED_ARCH", ARCH) != ARCH:
        raise ValueError("Unexpected benchmark CPU")
    if reference and sha256(reference) != REFERENCE_SHA256:
        raise ValueError("Unexpected Rhun 0.8 builder digest")
    metadata = dict(os=OS, arch=ARCH, rounds=rounds, archives={},
                    zstd=subprocess.check_output(["zstd", "--version"], text=True).strip(),
                    builder=sha256(candidate) if candidate else None,
                    reference=REFERENCE_SHA256 if reference else None)
    with TemporaryDirectory(dir=BUILDER.parent) as tmp:
        root = Path(tmp)
        tools = loader_path(root)
        paths, base, extra = fixtures(root, mib)
        merged = base | extra
        archives = metadata["archives"]
        for fmt, path in paths.items():
            archives[fmt] = dict(bytes=path.stat().st_size, sha256=sha256(path),
                                 mib=len(extra) if fmt == "python" else len(base))
            if candidate and fmt != "python":
                archives[fmt]["blake3"] = subprocess.check_output(["b3sum", path], text=True).split()[0]
        cases = []
        with signing_key(root) as (key, sign):
            for builder, version in ((reference, "0.8"), (candidate, "Current")):
                if not builder:
                    continue
                old = version == "0.8"
                for fmt in ("zip", "tzst"):
                    path = paths[fmt]
                    for algo in (["sha256"] if old else ["sha256", "blake3"]):
                        digest = ("blake3:" if algo == "blake3" else "") + archives[fmt][algo]
                        desc = row(path, fmt, len(base), digest)
                        suffix = "ZIP" if fmt == "zip" else "tar.zst"
                        label = f"{version} {suffix} {'SHA-256' if algo == 'sha256' else 'BLAKE3'}"
                        app = signed_app(root, builder, key, sign, label, desc)
                        cases.append(Case(label, app, path, old))
                desc = row(paths["zip"], "zip", len(base), archives["zip"]["sha256"])
                desc += "component python " + row(paths["python"], "zip", len(extra), archives["python"]["sha256"])
                app = signed_app(root, builder, key, sign, f"{version} overlay", desc)
                for jobs in (1, 2):
                    label = f"{version}, {jobs} {'job' if jobs == 1 else 'jobs'}"
                    cases.append(Case(label, app, paths["zip"], old, jobs, paths["python"]))
        results = {case: [] for case in cases}
        for i in range(rounds):
            offset = i * len(cases) // rounds
            for order, case in enumerate(cases[offset:] + cases[:offset], 1):
                sample = measure(case, merged if case.component else base, tools)
                results[case].append(dict(round=i + 1, order=order, jobs=case.jobs, **sample))
        report(metadata, results)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, help="compare the digest-pinned Rhun 0.8 builder")
    parser.add_argument("--mib", type=int, default=192)
    parser.add_argument("--rounds", type=int, default=3)
    args = parser.parse_args()
    if not (1 <= args.mib <= 384 and 1 <= args.rounds <= 5):
        parser.error("choose 1–384 MiB and 1–5 rounds")
    benchmark(BUILDER, args.reference, args.mib, args.rounds)
