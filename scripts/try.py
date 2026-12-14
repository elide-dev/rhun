#!/usr/bin/env python3
"""Try a standalone installer inside two disposable Linux containers."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import uuid

IMAGE = "python:3.13-slim-bookworm"
RUN = ["docker", "run", "--rm", "--init", "--read-only", "--user", "65532:65532",
       "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--pids-limit", "256",
       "--env", "DO_NOT_TRACK=1", "--env", "HOME=/tmp", "--env", "TMPDIR=/tmp"]
# Docker can inject proxy settings from its client config, even for offline runs.
OFFLINE = ["--network", "none", "--pull=never"]
for scheme in ("http", "https", "ftp", "all", "no"):
    OFFLINE.extend(["--env", scheme + "_proxy=", "--env", scheme.upper() + "_PROXY="])

INSTALL = """
export HOME=/tmp/home
mkdir -m 700 /tmp/input "$HOME"
tar -xf - -C /tmp/input
/bin/sh /tmp/input/installer.exe --plain --prefix /tmp/app "$@"
"""


def local_file(value):
    p = Path(value)
    if not p.is_file():
        raise argparse.ArgumentTypeError(f"expected a local file: {p}")
    return p


def parse(argv):
    parser = argparse.ArgumentParser(description=__doc__,
                                     epilog="Append -- COMMAND [ARGS ...] or use a terminal for a shell.")
    parser.add_argument("installer", type=local_file)
    parser.add_argument("--archive", type=local_file, help="Linux ZIP, TGZ or TXZ for the Docker host, offline")
    parser.add_argument("--require-attestation", action="store_true", help="require signed upstream proof")
    split = argv.index("--") if "--" in argv else len(argv)
    args = parser.parse_args(argv[:split])
    args.command = argv[split + 1:]
    args.tty = sys.stdin.isatty() and sys.stdout.isatty()
    if not args.command:
        if not args.tty or split != len(argv):
            parser.error("supply -- COMMAND [ARGS ...] or run in a terminal")
        args.command = ["/bin/sh"]
    return args


@contextmanager
def storage(directory):
    volume = "trial-" + uuid.uuid4().hex
    subprocess.run(["docker", "volume", "create", volume], check=True, stdout=subprocess.DEVNULL)
    try:
        yield f"type=volume,src={volume}"
    finally:
        # --rm normally handles both containers. If the client was interrupted,
        # remove only a container whose ID it saved in our private directory.
        for cid in directory.glob("*.cid"):
            value = cid.read_text().strip()
            if len(value) == 64 and all(c in "0123456789abcdef" for c in value):
                subprocess.run(["docker", "rm", "-f", value], stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL)
        subprocess.run(["docker", "volume", "rm", volume], check=True, stdout=subprocess.DEVNULL)


def send_inputs(stream, files):
    # Fixed member names, no host paths, ownership or bind mounts.
    with tarfile.open(fileobj=stream, mode="w|", bufsize=1 << 20) as bundle:
        for path, name in files:
            with path.open("rb") as source:
                entry = tarfile.TarInfo(name)
                entry.size = os.fstat(source.fileno()).st_size
                entry.mode = 0o700
                bundle.addfile(entry, source)


def install(args, mount, directory):
    files = [(args.installer, "installer.exe")]
    options = []
    if args.archive:
        suffix = args.archive.suffix.lower()
        name = "payload" + (suffix if suffix in (".txz", ".tgz") else ".zip")
        files.append((args.archive, name))
        options += ["--archive", f"/tmp/input/{name}"]
    if args.require_attestation:
        options.append("--require-attestation")
    command = [*RUN, "--cidfile", directory / "install.cid", "--interactive",
               "--mount", mount + ",dst=/tmp", *(OFFLINE if args.archive else []),
               IMAGE, "/bin/sh", "-ec", INSTALL, "install", *options]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=sys.stderr) as child:
        try:
            with child.stdin:
                send_inputs(child.stdin, files)
            return child.wait()
        except BrokenPipeError:
            return child.wait() or 1
        except BaseException:
            child.kill()
            raise


def run(args):
    with TemporaryDirectory() as tmp, storage(Path(tmp)) as mount:
        directory = Path(tmp)
        status = install(args, mount, directory)
        if status:
            return status
        command = [*RUN, "--cidfile", directory / "trial.cid", *OFFLINE, "--interactive",
                   "--mount", mount + ",dst=/opt/app,volume-subpath=app,readonly",
                   "--tmpfs", "/tmp:exec,nosuid,nodev,mode=1777,size=512m", "--workdir", "/tmp",
                   "--env", "PATH=/opt/app/bin:/usr/local/bin:/usr/bin:/bin"]
        if args.tty:
            command.append("--tty")
        return subprocess.run([*command, IMAGE, *args.command]).returncode


def interrupted(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        status = run(parse(sys.argv[1:]))
    except subprocess.CalledProcessError as error:
        status = error.returncode
    except KeyboardInterrupt:
        status = 130
    except OSError as error:
        sys.exit(str(error))
    sys.exit(status if status >= 0 else 128 - status)
