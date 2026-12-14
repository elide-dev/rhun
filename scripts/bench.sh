#!/bin/sh
# CI supplies digest-checked release candidates. Do not rebuild them here.
set -eu
manifest=benchmarks/Cargo.toml
mise exec aqua:nextest-rs/nextest/cargo-nextest@0.9.152 -- \
  cargo nextest run --locked --release --manifest-path "$manifest"
cargo run --locked --release --manifest-path "$manifest" -- measure >build/benchmarks.json.tmp
mv build/benchmarks.json.tmp build/benchmarks.json
python3 - <<'PY'
import json
from pathlib import Path

report = json.loads(Path("build/benchmarks.json").read_text())
print(f"### {report['os']} {report['arch']} · {report['rounds']} measured runs per case\n")
print("| Command | Median latency | Peak RSS |")
print("| --- | ---: | ---: |")
for case in report["results"]:
    print(f"| {case['case']} | {case['median_ns'] / 1e6:.2f} ms "
          f"| {case['peak_rss_bytes'] / 2**20:.2f} MiB |")
PY
