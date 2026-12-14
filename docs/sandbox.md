# Enforcing a dry run

```sh
sh build/elide-install.exe --plan
sh build/elide-install.exe --dry-run --require-sandbox --json
```

Both plan commands inspect the release and report the selected installation without downloading the payload or modifying the destination. The text plan reports the active sandbox. In JSON, check `sandbox`.

| Value | Protection |
| --- | --- |
| `landlock` | Linux Landlock plus the Cosmopolitan seccomp filter |
| `pledge` | Linux seccomp filter when Landlock is unavailable |
| `unavailable` | Application checks only, including on macOS and Windows |

Use `--require-sandbox` in automation that depends on kernel enforcement. It requires both filters, fails before printing a plan if either cannot be installed and is only valid with `--plan` or `--dry-run`. Ordinary planning remains usable on unsupported hosts. Unexpected failures while applying the filters stop the plan.

## What is restricted

The [plan sandbox](../src/sandbox.zig) runs on the single installer thread after installer verification and argument parsing. It closes stdin and extra inherited descriptors, sets `PR_SET_NO_NEW_PRIVS`, and installs an empty allowlist for file mutation and execution. It adds kernel access rights according to the [Landlock ABI](https://docs.kernel.org/userspace-api/landlock.html), including TCP bind and connect from ABI 4.

[Cosmopolitan 5.0.0 pledge](https://github.com/jart/cosmopolitan/blob/5.0.0/libc/calls/pledge.c) adds a seccomp filter allowing only `stdio rpath flock`. This blocks new network connections, socket creation and metadata changes such as chmod even where Landlock lacks the relevant checks. Read-only opens and shared locking allow the profile preflight to inspect the existing shell configuration.

## Limits

The filters guard the installer’s planning code. The shell, APE loader and initial installer verification run earlier. The bundled shell loader uses a temporary directory that is removed on exit. The process retains read access and can write to stdout and stderr, including any files the caller redirected them to. Authenticate an installer before running it. A compromised executable could skip its own sandbox.

## Test it

Run `python3 tests/sandbox.py` after building, or run `python3 tests/sandbox.py --docker` to exercise a Linux kernel from a Docker host. The Docker test requires the `python:3.13-slim-bookworm` image. It runs with a read-only root filesystem, no external network and a writable temporary directory. The test checks both a real profile plan and [deliberate operations](../tests/landlock.c) against disposable files and a loopback socket. It checks Landlock separately so that the seccomp filter cannot hide a broken filesystem rule.
