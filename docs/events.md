# Installation events

Run a portable installer with `--events=jsonl` to follow a live installation.
For example, a wrapper can record timings for the base runtime and Python
while controlling whether to export them.

```sh
sh ./elide-install.exe --with-python --no-path --no-telemetry \
  --prefix "$HOME/.elide" --events=jsonl >install.jsonl
```

Read stdout one line at a time. Keep stderr separate for human diagnostics.
Each line contains one JSON object. Check the exit status as well as the last
record. A killed process or a launcher failure can leave an incomplete stream.

## Version 1

```json
{"v":1,"event":"start","op_id":1,"phase":"download","component":"base","elapsed_ms":25,"duration_ms":0,"bytes":0,"total":15000,"ok":null,"error":null}
```

| Field | Meaning |
| --- | --- |
| `v` | Schema version. Allow additional fields within version 1. |
| `event` | Each `start` has zero or more `progress` records and one `complete` or `failure`. The last record for the process is `result`. |
| `op_id` | Integer identifying one operation within this process. Zero is reserved for the final result. |
| `phase` | `download`, `read` (local file or cache), `verify`, `extract`, `overlay`, `stage`, `publish`, `install` or `cleanup`. |
| `component` | `base`, a component identifier such as `python`, or an empty string for the whole installation. |
| `elapsed_ms` | Milliseconds since the event stream opened. Use the result's elapsed time for the whole run. |
| `duration_ms` | Milliseconds since this operation started. Operations can overlap. |
| `hash_us` | On successful `verify` completion, microseconds spent inside digest updates and finalization, including retried work. |
| `bytes`, `total` | Cumulative bytes processed and expected for this operation. Zero total means unknown or inapplicable. Extraction counts expanded bytes. |
| `ok` | Null during the operation, true on success and false on failure. |
| `error` | Null or one of `setup`, `download`, `read`, `verify`, `extract`, `overlay`, `install`, `integration`, `cancelled`. |

Pair records by `op_id` even when several downloads are in flight. A wrapper
can use each start and end time to create a span. Progress is limited to one
update per operation per 100 ms. On a handled failure, unfinished peers may
report `cancelled`. Use the final result for the overall error category.
Setup failures can produce a result before any operations start.

A `verify` operation starts with the first staged bytes and finishes after
the input length and EOF checks. Its duration includes waits for more bytes.
Use the union of the `read` or `download` and `verify` intervals to measure
elapsed input time. Adding their durations double-counts the overlap.
A range retry starts a fresh digest while progress retains its high-water mark.
`hash_us` measures elapsed time in the digest code and can include preemption.

After the final overlay, `stage` validates the launcher and records the
installation, `publish` makes the tree live, and `install` finishes integration
and previous-version handling. `cleanup` covers final staging cleanup,
including on handled failures. These operations have an empty component.
In 0.8, `install` included staging and publication.

The stream contains no URLs, credentials, environment values, paths or raw
diagnostics. It stays local. Publisher-configured [reporting](reporting.md)
is separate and can be disabled with `--no-telemetry`. For an offline plan
use `--plan --json`. For workflow groups and a job summary use
[`--github-actions`](actions.md). Each output mode runs separately.
