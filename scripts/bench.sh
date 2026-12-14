#!/bin/sh
# CI supplies digest-checked release candidates. Do not rebuild them here.
set -eu
manifest=benchmarks/Cargo.toml
mise exec aqua:nextest-rs/nextest/cargo-nextest@0.9.152 -- \
  cargo nextest run --locked --release --manifest-path "$manifest"
python3 - "$manifest" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

def measure(directory):
    return json.loads(subprocess.check_output([
        "cargo", "run", "--locked", "--release", "--manifest-path", sys.argv[1], "--", "measure",
    ], env=dict(os.environ, RHUN_BENCH_BIN_DIR=directory)))

report = measure("build")
base = {}
if directory := os.environ.get("BASE_BINARIES"):
    report["base"] = measure(directory)
    base = {r["case"]: r["median_ns"] for r in report["base"]["results"]}
tmp = Path("build/benchmarks.json.tmp")
tmp.write_text(json.dumps(report, indent=2) + "\n")
tmp.replace("build/benchmarks.json")
print(f"### {report['os']} {report['arch']} · {report['rounds']} measured runs per case\n")
print("| Command | Median latency | Peak RSS |" + (" Base latency | Change |" if base else ""))
print("| --- | ---: | ---: |" + (" ---: | ---: |" if base else ""))
for case in report["results"]:
    comparison = ""
    if base and case["case"] in ("build-23", "help-23") and case["case"] not in base:
        comparison = " N/A | N/A |"
    elif base:
        before = base[case["case"]]
        comparison = f" {before / 1e6:.2f} ms | {case['median_ns'] / before - 1:+.1%} |"
    print(f"| {case['case']} | {case['median_ns'] / 1e6:.2f} ms "
          f"| {case['peak_rss_bytes'] / 2**20:.2f} MiB |{comparison}")
PY
