"""Exercise the Windows handoff without installing software or displaying UAC."""
import base64
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory


SCRIPT = (Path(__file__).resolve().parents[1] / "scripts/native/windows.ps1").read_text("ascii")
WINDOWS = os.name == "nt"
if WINDOWS:
    SYSTEM = Path(os.environ["SystemRoot"]) / "System32"
    POWERSHELL = SYSTEM / "WindowsPowerShell/v1.0/powershell.exe"
else:
    POWERSHELL = "pwsh"


def invoke(root, script, expected=0, **inputs):
    if WINDOWS:
        # The runner uses PowerShell 7 by default. Windows PowerShell 5.1
        # must resolve its own Security module, just like the embedded helper.
        inputs["PSMODULEPATH"] = str(POWERSHELL.parent / "Modules")
    command = base64.b64encode(script.encode("utf-16le")).decode("ascii")
    result = subprocess.run([POWERSHELL, "-NoProfile", "-NonInteractive", "-OutputFormat", "Text",
                             "-EncodedCommand", command],
                            env={**os.environ, **inputs}, cwd=root, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=45)
    assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
    return result


def inputs(path, publisher, mode="verify"):
    return dict(RHUN_NATIVE_PATH=str(path), RHUN_NATIVE_FORMAT=path.suffix[1:],
                RHUN_NATIVE_MODE=mode, RHUN_NATIVE_PUBLISHER=publisher,
                RHUN_NATIVE_SHA256=hashlib.sha256(path.read_bytes()).hexdigest())


def signed_stage(builder, archive, pin):
    from native_descriptor import signing_key
    from test import run

    with TemporaryDirectory() as directory:
        root = Path(directory).resolve()
        scratch = root / "scratch [1] $ & path"
        scratch.mkdir()
        release, descriptor, installer = (root / n for n in ("app.rhun", "elide.run", "app.exe"))
        data = archive.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        release.write_bytes((
            "Example 1 39\n"
            f"windows amd64 base default exe {len(data)} {digest} https://example.invalid/app.exe\n"
            f"publisher sha256 {pin}\n"
            f"windows amd64 base wrong exe {len(data)} {digest} https://example.invalid/app.exe\n"
            f"publisher sha256 {'0' * 64}\n"
        ).encode())
        with signing_key(root) as (key, sign):
            run(builder, "--prepare", key, release, descriptor)
            run(builder, "--seal", key, descriptor, sign(descriptor), installer)
            run(builder, "--verify", key, installer)
        env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))
        for flavor, status in (("--default", 0), ("--wrong", 1)):
            result = subprocess.run([installer, "--verify-only", flavor, "--archive", archive],
                                    env=env, capture_output=True, timeout=60)
            expected = (b"Native publisher verified" if not status else
                        b"native publisher verification failed")
            # Cosmopolitan 5 returns POSIX wait status to a Win32 parent.
            assert result.returncode == status << 8 and expected in result.stderr, (
                flavor, result.returncode, result.stdout, result.stderr)
            assert b"exited with code" not in result.stderr
            assert not list(scratch.glob("install-*")), list(scratch.iterdir())
        # The generated pwsh launcher normalizes ordinary exit codes for scripts.
        dist = root / "dist"
        run(builder, "--bootstrap", "https://example.invalid", "test", installer, dist)
        wrapper = root / "wrapper.ps1"
        wrapper.write_text(r"""
function Invoke-WebRequest {
    param($Uri, $OutFile, $SslProtocol, [switch]$AllowInsecureRedirect,
          $MaximumRedirection, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds)
    [IO.File]::Copy($env:FIXTURE, $OutFile)
}
& "$PSScriptRoot/dist/install.ps1" @args
exit $LASTEXITCODE
""")
        result = subprocess.run(["pwsh", "-NoProfile", "-File", wrapper, "--wrong",
                                 "--verify-only", "--archive", archive], timeout=60,
                                capture_output=True, env=dict(env, FIXTURE=str(installer)))
        assert result.returncode == 1 and b"native publisher verification failed" in result.stderr, result
        assert not list(scratch.glob("installer-*"))
        # This signed fixture is the OS hostname utility, with no installer side effects.
        result = subprocess.run([installer, "--allow-native", "--archive", archive],
                                env=env, capture_output=True, timeout=60)
        assert result.returncode == 0 and b"exited with code 0" in result.stderr, result
        assert b"handoff finished" in result.stdout and not list(scratch.glob("install-*"))
        print("Signed Windows stage verified and rejected pins, launched a utility and cleaned up")


def cached_msi(root):
    # Some hosted Windows images keep signed .NET and VC++ packages in the
    # installer cache. Exercise the actual MSI trust provider without installing
    # anything on the runner. Never search a developer's machine.
    if os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        return
    path = root / "payload.msi"
    source = r"""
        $root = [IO.Path]::Combine($env:ProgramData, 'Package Cache')
        if (-not [IO.Directory]::Exists($root)) { exit 0 }
        $count = 0
        foreach ($folder in [IO.Directory]::EnumerateDirectories($root)) {
            foreach ($item in [IO.Directory]::EnumerateFiles($folder, '*.msi')) {
                if ([IO.FileInfo]::new($item).Length -gt 8MB) { continue }
                if ((++$count) -gt 12) { exit 0 }
                $sig = Get-AuthenticodeSignature -LiteralPath $item
                if ($sig.Status -eq 'Valid') {
                    [IO.File]::WriteAllBytes($env:RHUN_NATIVE_PATH, [IO.File]::ReadAllBytes($item))
                    [Console]::WriteLine([Convert]::ToBase64String($sig.SignerCertificate.RawData))
                    exit 0
                }
            }
        }
    """
    der = base64.b64decode(invoke(root, source, RHUN_NATIVE_PATH=str(path)).stdout)
    if der:
        pin = hashlib.sha256(der).hexdigest()
        result = invoke(root, SCRIPT, **inputs(path, pin))
        assert b"publisher certificate verified" in result.stderr
        path.unlink()
        print("Verified a signed Windows Installer package from the runner image")


def authenticode(root, builder):
    # Copy a signed, read-only OS utility. Its sole output goes into the pipe.
    path = root / "payload.exe"
    shutil.copyfile(SYSTEM / "hostname.exe", path)
    source = r"""
        $cert = (Get-AuthenticodeSignature -LiteralPath $env:RHUN_NATIVE_PATH).SignerCertificate
        [Console]::WriteLine([Convert]::ToBase64String($cert.RawData))
    """
    der = base64.b64decode(invoke(root, source, RHUN_NATIVE_PATH=str(path)).stdout)
    assert der
    pin = hashlib.sha256(der).hexdigest()
    valid = inputs(path, pin)
    verified = invoke(root, SCRIPT, **valid)
    assert b"publisher certificate verified" in verified.stderr and not verified.stdout.strip()
    ran = invoke(root, SCRIPT, **inputs(path, pin, "launch"))
    assert b"exited with code 0" in ran.stderr and ran.stdout.strip()
    for field in ("RHUN_NATIVE_SHA256", "RHUN_NATIVE_PUBLISHER"):
        rejected = invoke(root, SCRIPT, 1, **{**inputs(path, pin, "launch"), field: "0" * 64})
        assert b"verification failed" in rejected.stderr and not rejected.stdout.strip()
    if builder:
        signed_stage(builder, path, pin)
    for suffix in ("exe", "msi"):
        bad = root / f"payload.{suffix}"
        bad.write_bytes(b"Unsigned bytes with a matching content digest")
        result = invoke(root, SCRIPT, 1, **inputs(bad, pin))
        assert b"verification failed" in result.stderr
        bad.unlink()


# Substitute the two OS calls in a test-only copy. The shipped script has no
# trust override or test command. Assert the actual ProcessStartInfo and make
# the child expose its exit code only after WaitForExit.
DOUBLES = r"""
class FakeChild {
    [int] $ExitCode = -1
    [void] WaitForExit() {
        [Console]::Error.WriteLine('test-wait')
        $this.ExitCode = [int]$env:TEST_EXIT
    }
    [void] Dispose() { [Console]::Error.WriteLine('test-disposed') }
}
function Invoke-TestStart {
    if ($env:OS -eq 'Windows_NT') {
        try {
            [IO.File]::OpenWrite($path).Dispose()
            throw 'file can be modified during handoff'
        } catch [IO.IOException] {}
    }
    if ($env:RHUN_NATIVE_PATH -or $env:RHUN_NATIVE_SHA256) { throw 'unexpected environment' }
    if ($format -eq 'msi') {
        if ($start.FileName -cne [IO.Path]::Combine([Environment]::SystemDirectory, 'msiexec.exe') -or
            $start.Arguments -cne ('/i "' + $path + '" /norestart')) { throw 'unexpected MSI command' }
    } elseif ($start.FileName -cne $path -or $start.Arguments) { throw 'unexpected EXE command' }
    if ($start.UseShellExecute) {
        if ($start.Verb -cne 'runas') { throw 'unexpected verb' }
        [Console]::Error.WriteLine('test-elevate')
        if ($env:TEST_STEP -eq 'denied') { throw [ComponentModel.Win32Exception]::new(1223) }
    } else {
        if ($start.Verb) { throw 'unexpected verb' }
        [Console]::Error.WriteLine('test-direct')
        if ($env:TEST_STEP -eq 'cancel-retry') { [IO.File]::WriteAllText($path + '.cancel', '') }
        if ($env:TEST_STEP -eq 'blocked') { throw [ComponentModel.Win32Exception]::new(5) }
        if ($env:TEST_STEP) { throw [ComponentModel.Win32Exception]::new(740) }
    }
    return [FakeChild]::new()
}
"""


def simulated(root):
    auth = r"Microsoft.PowerShell.Security\Get-AuthenticodeSignature -LiteralPath $path"
    start = "[Diagnostics.Process]::Start($start)"
    assert SCRIPT.count(auth) == SCRIPT.count(start) == 1
    script = DOUBLES + SCRIPT.replace(start, "Invoke-TestStart").replace(
        auth, "@{Status = 'Valid'; SignerCertificate = @{RawData = [byte[]](1,2,3)}}")
    pin = hashlib.sha256(bytes([1, 2, 3])).hexdigest()

    def scenario(fmt, code, expected, step="", mode="launch"):
        # On non-Windows hosts a drive-letter path is just a single filename.
        path = root / f"payload.{fmt}" if WINDOWS else Path(r"C:\private dir\payload." + fmt)
        file = root / path
        file.write_bytes(b"fixture")
        kwargs = inputs(file, pin, mode)
        kwargs["RHUN_NATIVE_PATH"] = str(path)
        cancel = Path(str(file) + ".cancel")
        if step == "cancel":
            cancel.touch()
        result = invoke(root, script, expected, TEST_EXIT=str(code), TEST_STEP=step, **kwargs)
        started = mode == "launch" and step != "cancel"
        elevated = step in ("approved", "denied") and fmt == "exe"
        waited = started and step in ("", "approved") and (fmt == "exe" or not step)
        for event, count in (("direct", started), ("elevate", elevated),
                             ("wait", waited), ("disposed", waited)):
            assert result.stderr.count(f"test-{event}".encode()) == count, (step, result.stderr)
        if waited:
            assert f"exited with code {code}.".encode() in result.stderr
        file.unlink()
        cancel.unlink(missing_ok=True)

    scenario("exe", 0, 0, mode="verify")
    scenario("exe", 0, 1, mode="unknown")
    scenario("exe", 0, 3, "cancel")
    scenario("exe", 0, 3, "cancel-retry")
    scenario("exe", 0, 0, "approved")
    scenario("exe", 0, 3, "denied")
    scenario("exe", 0, 2, "blocked")
    scenario("exe", 3010, 2)
    scenario("msi", 0, 2, "denied")
    for code, expected in ((0, 0), (1602, 3), (1223, 3), (1603, 2), (3010, 5), (1641, 5)):
        scenario("msi", code, expected)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="handoff [a] $ & ") as directory:
        root = Path(directory).resolve()
        simulated(root)
        print("Simulated Windows elevation, cancellation, exit status and cleanup passed")
        if WINDOWS:
            authenticode(root, Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else None)
            print("Windows Authenticode, certificate pin and signed utility launch passed")
            cached_msi(root)
        assert not list(root.iterdir())
