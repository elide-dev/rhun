"""Run piped and file bootstraps with offline download doubles and private scratch."""
import errno
import fcntl
import hashlib
import os
from pathlib import Path
import pty
import select
import shutil
import subprocess
import termios
import time
from tempfile import TemporaryDirectory
import unittest
import zipfile

from standalone import loader_path
from test import ARCH, OS

ROOT = Path(__file__).resolve().parents[1]
TEMPLATES = ROOT / "scripts/bootstrap"
URL = "https://downloads.example:4443/myapp/installer.exe"
ARGS = ["--plan", "--prefix", "a path with spaces", "it's quoted", 'x"y', "", "$(touch injected)"]

# The shell fixture records exact argument boundaries, requires private scratch,
# and exercises cleanup of nested temporary files created during installation.
PAYLOAD = b"""#!/bin/sh
set -eu
[ "$0" = "$TMPDIR/installer.exe" ]
mkdir "$TMPDIR/partial"
printf 'test' > "$TMPDIR/partial/asset"
printf '%s\\0' "$@" > "$HOME/ran"
if [ "$1" = --interactive ]; then
    [ -t 0 ] && [ -t 1 ] && [ -t 2 ] || exit 17
    echo 'terminal' > "$HOME/tty"
fi
exit "${RETURN_CODE:-0}"
"""

CURL = '''#!/bin/sh
set -eu
if [ "$1" = "${EXPECTED_URL%/*}/install.sh" ]; then
    exec dd if="$HOME/install.sh" 2>/dev/null
fi
[ "$1" = -q ]
case " $* " in
  *" --proto =https --proto-redir =https --tlsv1.2 --retry 3 "*) ;;
  *) exit 61 ;;
esac
while [ "$1" != --output ]; do shift; done
[ "$3" = "$EXPECTED_URL" ]
dd if="$HOME/download" of="$2" 2>/dev/null
exit "${CURL_FAILURE:-0}"
'''

POWERSHELL = r'''
function Invoke-WebRequest {
    param($Uri, $OutFile, $SslProtocol, [switch]$AllowInsecureRedirect,
          $MaximumRedirection, $OperationTimeoutSeconds, $ConnectionTimeoutSeconds)
    if ($Uri -ne $env:EXPECTED_URL -or $SslProtocol -ne 'Tls13' -or
        $AllowInsecureRedirect -or $MaximumRedirection -ne 5) { throw 'Unexpected request' }
    [IO.File]::Copy($env:HOME + '/download', $OutFile)
    if ($env:CURL_FAILURE) { throw 'Simulated transfer failure' }
}
& "$PSScriptRoot/install.ps1" @args
exit $LASTEXITCODE
'''


def terminal_session():
    # Give the piped shell a controlling terminal independent of its stdin.
    os.setsid()
    fcntl.ioctl(1, termios.TIOCSCTTY, 0)


class Bootstrap(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.scratch = self.home / "temporary files"
        self.scratch.mkdir()
        self.env = dict(PATH=f"{self.home}:{os.environ['PATH']}", HOME=str(self.home),
                        TMPDIR=str(self.scratch), EXPECTED_URL=URL, TERM="xterm-256color",
                        POWERSHELL_TELEMETRY_OPTOUT="1", POWERSHELL_UPDATECHECK="Off")
        curl = self.home / "curl"
        curl.write_text(CURL)
        curl.chmod(0o700)
        self.download = self.home / "download"
        self.ran = self.home / "ran"
        self.download.write_bytes(PAYLOAD)
        (self.home / "wrapper.ps1").write_text(POWERSHELL)
        self.render(PAYLOAD)

    def render(self, payload):
        for ext in ("sh", "ps1"):
            name = "install." + ext
            source = (TEMPLATES / name).read_text()
            script = source.replace("@RHUN_URL@", URL).replace("@RHUN_SHA256@",
                                                              hashlib.sha256(payload).hexdigest())
            self.assertNotIn("rhun", script.lower())
            (self.home / name).write_text(script)

    def run_script(self, *args, shell="sh", pipe=True, env=None, tty=False):
        cmd = [shell]
        if shell == "pwsh":
            cmd.extend(["-NoLogo", "-NoProfile", "-NonInteractive", "-File", "wrapper.ps1"])
            pipe = False
        else:
            cmd.extend(["-s", "--"] if pipe else ["install.sh"])
        data = (self.home / "install.sh").read_bytes() if pipe else None
        options = dict(env=self.env | (env or {}), cwd=self.home)
        if tty:
            master, slave = pty.openpty()
            self.addCleanup(os.close, master)
            termios.tcsetwinsize(slave, (24, 100))
            proc = subprocess.Popen([*cmd, *args], stdin=subprocess.PIPE,
                                    stdout=slave, stderr=slave, preexec_fn=terminal_session, **options)
            os.close(slave)
            try:
                proc.stdin.write(data)
                proc.stdin.close()
                output = bytearray()
                deadline = time.monotonic() + 10
                while select.select([master], [], [], max(0, deadline - time.monotonic()))[0]:
                    try:
                        block = os.read(master, 8192)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        break
                    if not block:
                        break
                    output.extend(block)
                result = subprocess.CompletedProcess(proc.args, proc.wait(timeout=1), b"", bytes(output))
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
        else:
            result = subprocess.run([*cmd, *args], input=data, capture_output=True,
                                    timeout=20, **options)
        self.assertEqual(list(self.scratch.iterdir()), [], result.stderr)
        self.assertFalse((self.home / "injected").exists())
        return result

    def success_and_failure(self, shell, pipe):
        result = self.run_script(*ARGS, shell=shell, pipe=pipe, env={"RETURN_CODE": "42"})
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.ran.read_bytes(), b"\0".join(s.encode() for s in ARGS) + b"\0")
        self.ran.unlink()
        result = self.run_script(*ARGS, shell=shell, pipe=pipe, env={"CURL_FAILURE": "22"})
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.ran.exists())
        self.download.write_bytes(PAYLOAD + b"\n")
        result = self.run_script(*ARGS, shell=shell, pipe=pipe)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"SHA-256 mismatch", result.stderr)
        self.assertFalse(self.ran.exists())

    def test_pipe(self):
        self.success_and_failure("sh", True)

    def test_shell_file(self):
        self.success_and_failure("sh", False)

    @unittest.skipUnless(shutil.which("dash"), "dash unavailable")
    def test_dash(self):
        self.success_and_failure("dash", True)

    @unittest.skipUnless(shutil.which("pwsh"), "PowerShell 7.4+ unavailable")
    def test_powershell(self):
        self.success_and_failure("pwsh", False)

    def test_interactive_pipe(self):
        self.assertNotEqual(self.run_script("--interactive").returncode, 0)
        self.assertFalse(self.ran.exists())
        result = self.run_script("--interactive", tty=True)
        self.assertEqual(result.returncode, 0)
        self.assertTrue((self.home / "tty").exists())

    def test_retained_mount(self):
        # A busy image must never be traversed by the outer cleanup handler.
        payload = b'#!/bin/sh\nmkdir -p "$TMPDIR/install-test/image"\nexit 1\n'
        self.download.write_bytes(payload)
        self.render(payload)
        commands = [["sh", "install.sh"]]
        if os.uname().sysname == "Darwin" and shutil.which("pwsh"):
            commands.append(["pwsh", "-NoProfile", "-File", "wrapper.ps1"])
        for cmd in commands:
            p = subprocess.run(cmd, cwd=self.home, env=self.env, capture_output=True, timeout=20)
            self.assertNotEqual(p.returncode, 0)
            self.assertIn(b"Close the installer", p.stderr)
            work, = self.scratch.iterdir()
            self.assertTrue((work / "install-test/image").is_dir())
            self.assertFalse((work / "installer.exe").exists())
            shutil.rmtree(work)

    def test_minimal_bash_install(self):
        # Both requests use the offline curl fixture. Apart from the shells
        # and hash command, only the five loader utilities are on PATH.
        tools = Path(loader_path(self.home))
        (tools / "curl").symlink_to(self.home / "curl")
        (tools / "bash").symlink_to(shutil.which("bash"))
        digest = next(name for name in ("sha256sum", "shasum", "openssl") if shutil.which(name))
        (tools / digest).symlink_to(shutil.which(digest))
        env = self.env | {"PATH": str(tools)}
        payload = self.home / "app.zip"
        with zipfile.ZipFile(payload, "w", zipfile.ZIP_DEFLATED) as archive:
            archive.writestr("bin/hello", b"installed")
        data = payload.read_bytes()
        desc = self.home / "example.rhun"
        desc.write_text(f"Example 1 39\n{OS} {ARCH} base default zip {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} https://example.invalid/app.zip\n")
        builder = ["sh", ROOT / "build/rhun.exe"]
        installer = self.home / "app.exe"
        output = self.home / "distribution"
        subprocess.run([*builder, desc, installer], env=env, check=True, capture_output=True)
        subprocess.run([*builder, "--bootstrap", "https://downloads.example:4443", "myapp",
                        installer, output], env=env, check=True, capture_output=True)
        shutil.copyfile(output / "installer.exe", self.download)
        shutil.copyfile(output / "install.sh", self.home / "install.sh")
        piped = subprocess.run(["bash", "-o", "pipefail", "-c",
                                'curl "${EXPECTED_URL%/*}/install.sh" | '
                                'bash -s -- --archive "$HOME/app.zip" --prefix "$HOME/my app"'],
                               env=env, capture_output=True, timeout=20)
        self.assertEqual(piped.returncode, 0, piped.stderr)
        self.assertEqual((self.home / "my app/bin/hello").read_bytes(), b"installed")
        self.assertEqual(list(self.scratch.iterdir()), [])
        before = installer.read_bytes()
        refused = subprocess.run(["sh", installer, "--assimilate"], capture_output=True,
                                 env=env, timeout=20)
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(installer.read_bytes(), before)
        self.assertEqual(list(self.scratch.iterdir()), [])

    def test_real_installer(self):
        output = self.home / "distribution"
        subprocess.run(["sh", ROOT / "build/rhun.exe", "--bootstrap",
                        "https://downloads.example:4443", "myapp", ROOT / "build/elide-install.exe",
                        output], check=True, stdout=subprocess.PIPE, env=self.env)
        shutil.copyfile(output / "installer.exe", self.download)
        for script in ("install.sh", "install.ps1"):
            shutil.copyfile(output / script, self.home / script)
        plan = self.run_script("--plan", "--json")
        self.assertEqual(plan.returncode, 0, plan.stderr)
        self.assertIn(b'"name":"Elide"', plan.stdout)
        if shutil.which("pwsh"):
            native = self.run_script("--plan", "--json", shell="pwsh")
            self.assertEqual(native.returncode, 0, native.stderr)
            self.assertEqual(native.stdout, plan.stdout)
        ci = self.run_script("--interactive", tty=True, env={"CI": "1"})
        self.assertNotEqual(ci.returncode, 0)
        self.assertIn(b"human terminal", ci.stderr)


if __name__ == "__main__":
    unittest.main()
