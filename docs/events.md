# Installation events

Use `--events=jsonl-v2` to report the archives a portable installer selected,
where it read them and how long each operation took. A CI wrapper can apply
release and digest requirements during that same install. Existing consumers
can keep using `--events=jsonl` for version 1.

```sh
sh ./elide-install.exe --with-python --no-path --no-telemetry \
  --prefix "$HOME/.elide" --events=jsonl-v2 >install.jsonl
```

Read stdout one line at a time. Keep stderr separate for human diagnostics.
Each line contains one JSON object. Check the exit status as well as the last
record. A killed process or a launcher failure can leave an incomplete stream.

## Version 2

Each record has `v: 2`. Version 2 keeps the [operation fields](#operation-fields)
and adds a `selection` record per archive, first the base and then each requested
component. Its `op_id` matches the subsequent `read` or `download`. Only `start`
opens a timed operation. A failed installation may stop before starting every
selected archive.

| Selection field | Meaning |
| --- | --- |
| `format` | `zip`, `store`, `tgz`, `txz` or `tzst` for this archive. |
| `total` | Expected archive size in bytes. |
| `digest_algorithm` | `sha256` or `blake3`. |
| `jobs` | Worker budget for the installation, shared across transfers and extraction. |
| `source` | `github` for a GitHub release endpoint, `cdn` for other HTTPS origins, `local` for a supplied file or `cache` for a matching tool-cache entry. |

The source reflects the chosen endpoint before redirects, after mirror and
cache lookup. For example, Elide 1.6.4 has CDN-only rows, so `--github` still
reports `cdn`. A GitHub API request that redirects to object storage reports
`github`. Cache hits go through length and digest checks like other local files.

The final `complete` or `failure` for each transfer adds these fields.

| Transfer field | Meaning |
| --- | --- |
| `transfer_mode` | Final attempt using `ranges`, a `full` GET or a local `read`. A download that failed before dispatch reports `none`. |
| `range_count` | Number of slices in the range attempt, including any cancelled before reaching the server. Zero for a direct full GET or a read. |
| `retries` | Additional transfer attempts. A range fallback has `transfer_mode: "full"`, a positive `range_count` and `retries: 1`. |
| `transport_error` | Null or a bounded reason for a failed download. Values are `configuration`, `policy`, `tls`, `http`, `response` and `network`. Read `phase` and `error` on the failure record to distinguish an interrupted peer. |

The terminal `result` reports `release_verification` for the immutable GitHub
release and `trusted_attestation` for upstream build provenance. The latter is
true only for signed installers with verified build provenance. Release status
is `verified` when the release proof binds the selection, `absent` without
evidence, `rejected` for a failed release check or `unchecked` if startup
stopped before a determination. The installer checks the release proof before
transfer and verifies the actual archive bytes before extraction. Only report
success when the final `ok` is true and the process exits successfully.

### Example stream

Here the release proof passed, but two requested ranges fell back to a full
GET and the server returned an HTTP error. Cleanup ran before the final result.

```jsonl
{"v":2,"event":"selection","op_id":1,"phase":"download","component":"base","elapsed_ms":21,"duration_ms":0,"bytes":0,"total":524288,"ok":null,"error":null,"format":"zip","digest_algorithm":"sha256","jobs":2,"source":"cdn"}
{"v":2,"event":"start","op_id":1,"phase":"download","component":"base","elapsed_ms":22,"duration_ms":0,"bytes":0,"total":524288,"ok":null,"error":null}
{"v":2,"event":"failure","op_id":1,"phase":"download","component":"base","elapsed_ms":184,"duration_ms":162,"bytes":0,"total":524288,"ok":false,"error":"download","transfer_mode":"full","range_count":2,"retries":1,"transport_error":"http"}
{"v":2,"event":"start","op_id":594,"phase":"cleanup","component":"","elapsed_ms":184,"duration_ms":0,"bytes":0,"total":0,"ok":null,"error":null}
{"v":2,"event":"complete","op_id":594,"phase":"cleanup","component":"","elapsed_ms":185,"duration_ms":1,"bytes":0,"total":0,"ok":true,"error":null}
{"v":2,"event":"result","op_id":0,"phase":"install","component":"","elapsed_ms":185,"duration_ms":185,"bytes":0,"total":0,"ok":false,"error":"download","release_verification":"verified","trusted_attestation":false}
```

## Operation fields

Both versions use the same operation records. Version 1 begins with a
`start` or `result` record.

```json
{"v":1,"event":"start","op_id":1,"phase":"download","component":"base","elapsed_ms":25,"duration_ms":0,"bytes":0,"total":15000,"ok":null,"error":null}
```

| Field | Meaning |
| --- | --- |
| `v` | Schema version, 1 or 2. Allow additional fields within a version. |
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
elapsed input time. For [signed Zstandard chunks](tar.md#overlap-authenticated-transfer-and-extraction),
include `extract` in that union when measuring time through extraction.
Extraction starts after the first authenticated chunk and can include waits
for later chunks. Adding durations double-counts overlap. Both whole-file
and chunk digest work contribute to `hash_us`, excluding backpressure waits.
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
