# Optional installation reports

**Releases send nothing unless the publisher adds a reporting directive at build time.** The Elide example has no reporting endpoint. The installer has no user database, device ID, queued events or preference file. It reports the result of an installation attempt, never later use of the installed program.

## Configure a release

Add one line after the product header and before the distribution rows. The sink must be a fixed HTTPS OTLP/HTTP logs URL ending in `/v1/logs`. The optional last field is a **public** PostHog project token. Replace the placeholder with your own project token. Keep personal keys, secrets and private ingestion credentials out of the descriptor, which anyone can extract from the executable.

```text
telemetry opt-in https://us.i.posthog.com/i/v1/logs phc_YOUR_PUBLIC_PROJECT_TOKEN
```

Use your project's region. For the EU use `https://eu.i.posthog.com/i/v1/logs`. See [PostHog's OTLP log ingestion example](https://posthog.com/docs/logs/installation/pino). A collector that accepts unauthenticated OTLP/HTTP JSON can omit the token.

```text
telemetry opt-out https://logs.example.org/v1/logs
```

The first policy requires permission. The second enables success reports and non-terminal failure reports unless the user disables them. Evaluate whether this default is appropriate for your product before publishing. Disclose the recipient, field list, retention and opt-out instructions to your users. A fronting collector can apply separate IP handling, aggregation, rate limits and backend authentication. A public project token cannot authenticate the origin of a report.

To let a person approve an individual error report, enable the interactive capability and define the reporting question. Use the following lines together with your telemetry directive.

```text
interactive on
question confirm Install with these settings?
question report Share a failure report with the release team?
```

The usual installation questions still require `--interactive`. The separate failure question can appear after an attempted install in a supported human terminal, even without that flag. It shows the category and destination and defaults to **no**. When this question is available it takes precedence over an earlier opt-in. On a terminal without this question, automatic failure reporting is suppressed unless expressly enabled. A redirected, unattended run follows the release policy. Agent detection, plain output, redirected input or output, and unsupported terminals prevent prompts.

## User controls

| Setting | Result |
| --- | --- |
| `--plan` or `--plan --json` | Inspect the effective policy and destination without sending a report |
| `--telemetry` or `INSTALLER_TELEMETRY=1` | Allow this invocation to report to the compiled endpoint |
| `--no-telemetry` or `INSTALLER_TELEMETRY=0` | Suppress every report and reporting question |
| `DO_NOT_TRACK=1` or `OTEL_SDK_DISABLED=true` | Veto all reporting, even with `--telemetry` |

Any veto wins. `RHUN_TELEMETRY` is also recognized as an environment alias. Unknown nonempty preference values disable reporting. An endpoint cannot be supplied at runtime. Help, previews, plans, listings, verification-only modes, rejected installers and cancelled guided installs never send reports. Local `--archive` installs stay offline unless the user explicitly allows reporting.

## Exact data boundary

Each eligible attempt produces at most one [OTLP/HTTP JSON](https://opentelemetry.io/docs/specs/otlp/) log record. View successes and errors in [PostHog Logs](https://posthog.com/docs/logs). Failures are categorized error logs. No exception traces or person profiles are created by the installer.

| Field | Value |
| --- | --- |
| `service.name`, `service.version` | Product and release version from the descriptor. On failure this is the attempted version. |
| `os.type`, `os.version` | Target OS and major.minor kernel release from `uname` when available. macOS reports Darwin. |
| `install.success` | Whether publishing and requested integration completed successfully |
| `install.duration_ms`, `download.duration_ms` | Elapsed attempt and transfer times rounded up to 100 ms and capped at one hour. Local, skipped or unobserved transfers use zero. |
| `error.type` | On failure only, one of `setup`, `download`, `verify`, `extract`, `install`, `integration` or `crash` |
| OTLP envelope | Minute-rounded event time, fixed `installer` scope, INFO or ERROR severity, and `install.success` or `install.failure` body |

The payload excludes hostnames, usernames, paths, URLs, raw errors, command lines, proxy settings, trace IDs, stack traces, memory dumps and persistent identifiers. **The receiving network service can observe the connection's IP address and arrival time.** These reports minimize personal data. They cannot guarantee anonymity.

On eligible installs a parent process monitors the install worker. If the worker dies from a recognized fatal signal the parent can ask for consent and report a coarse crash category. No networking or prompting happens inside the faulting signal handler. Reports are best-effort. Startup failures, unsupported process supervision, forced kills or loss of both processes can prevent them. A two-second HTTP timeout, no redirects, TLS 1.3 certificate checks and no retries limit exporter work. Synchronous DNS lookup may outlast the HTTP timeout. A reporting failure does not change the install exit status.

Run `python3 tests/telemetry.py` for local TLS, privacy and consent tests. Run `python3 tests/crash.py` for fatal-signal handling in an isolated Linux container with a mock transport and core dumps disabled.

## Graphical installers

[Native installations](guide.md#native-installers) follow the same consent rules. The event body is `handoff.success` or `handoff.failure` and the corresponding attributes are `handoff.success` and `handoff.duration_ms`. The result describes the handoff only. Closing a GUI cannot establish the installed version. Recognized cancellations skip reporting. The native installer may have its own privacy settings.
