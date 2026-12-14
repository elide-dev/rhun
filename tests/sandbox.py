"""Test the real plan and kernel denials. Pass --docker for an isolated Linux run."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

INSTALLER = Path("build/elide-install.exe").resolve()


def build_probe(root):
    cosmo = subprocess.check_output(["mise", "where", "github:jart/cosmopolitan"],
                                    text=True).strip()
    compiler = Path(cosmo) / "bin/cosmocc"
    probe = root / "landlock.exe"
    obj = root / "landlock.o"
    subprocess.run(["sh", "scripts/compile.sh", "landlock", obj], check=True)
    subprocess.run([compiler, "-Os", "-D_COSMO_SOURCE", "-Isrc", "tests/landlock.c",
                    obj, "src/runtime_abi.c", "src/os_abi.c", "-o", probe], check=True)
    return probe


def exercise(home, installer, probe):
    profile = home / ".profile"
    profile.write_text("# untouched\n")
    destination = home / "install"
    env = dict(os.environ, HOME=str(home), ENV="", BASH_ENV="")

    def run(*args):
        return subprocess.run(["sh", installer, *args, "--prefix", destination],
                              cwd=home, env=env, text=True, capture_output=True, timeout=20)

    options = ["--json", "--add-path", "--shell", "sh", "--proxy", "https://proxy.example:443"]
    dry = run("--dry-run", *options)
    assert not dry.returncode, dry.stderr
    plan = json.loads(dry.stdout)
    mode = plan["sandbox"]
    assert mode in ("landlock", "pledge", "unavailable")
    assert plan["destination"] == str(destination) and str(profile) in plan["integration"]
    assert plan["transport"].startswith("Explicit HTTPS proxy")
    assert "Plan sandbox: " + mode in run("--plan").stdout
    strict = run("--plan", "--require-sandbox", *options)
    if mode == "landlock":
        assert not strict.returncode and json.loads(strict.stdout) == plan, strict.stderr
    else:
        assert strict.returncode and not strict.stdout and "sandbox" in strict.stderr
    invalid = run("--require-sandbox", "--archive", "missing")
    assert invalid.returncode and "requires --plan" in invalid.stderr
    assert not destination.exists() and profile.read_text() == "# untouched\n"
    print(f"Plan, strict mode and profile checks passed ({mode})")
    if not sys.platform.startswith("linux"):
        assert mode == "unavailable"
        return
    if mode == "unavailable":
        print("No syscall filter available, skipping kernel checks")
        return

    for case in ([mode, "landlock-only"] if mode == "landlock" else [mode]):
        cwd = home / case
        cwd.mkdir()
        subprocess.run(["sh", probe, case], cwd=cwd, env=env, check=True, timeout=20)
        assert list(cwd.iterdir()) == [cwd / "existing"]
        assert (cwd / "existing").read_bytes() == b"ok"
        print(f"Kernel denials passed ({case})")


def main():
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        if sys.argv[1:] == ["--docker"]:
            build_probe(root)
            shutil.copy2(INSTALLER, root / "installer.exe")
            shutil.copy2(__file__, root / "sandbox.py")
            subprocess.run([
                "docker", "run", "--rm", "--network", "none", "--read-only",
                "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
                "--user", f"{os.getuid()}:{os.getgid()}", "--env", "HOME=/tmp",
                "--tmpfs", "/tmp:exec,size=128m", "-v", f"{root}:/input:ro",
                "python:3.13-slim-bookworm", "python", "-I", "/input/sandbox.py", "--inside"
            ], check=True)
        elif sys.argv[1:] == ["--inside"]:
            exercise(root, Path("/input/installer.exe"), Path("/input/landlock.exe"))
        else:
            probe = build_probe(root) if sys.platform.startswith("linux") else None
            exercise(root, INSTALLER, probe)


if __name__ == "__main__":
    main()
