"""Exercise the embedded macOS adapter without opening a GUI or elevating."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import signal
import struct
import subprocess
import sys
from tempfile import mkdtemp


TEAM = "A23456789Z"
APP = "Setup Wizard.app"
PKG = "Setup Wizard.pkg"
INSTALLER = "/System/Library/CoreServices/Installer.app"
SCRIPT = Path("scripts/native/macos.sh").read_text()


def stand_in(tool, *args):
    """Only the in-memory test copy of the script can invoke these doubles."""
    scenario = os.environ["SCENARIO"]
    with open(os.environ["TRACE"], "a") as f:
        print(json.dumps([tool, *args]), file=f)
    if tool == "pkgutil":
        # A name or intermediate containing the desired ID must never match.
        signer = "B23456789Z" if scenario == "wrong-team" else TEAM
        print(f"    1. Developer ID Installer: Example ({TEAM}) ({signer})")
        print(f"    2. Developer ID Certification Authority ({TEAM})")
        return int(scenario == "invalid")
    if tool == "codesign":
        assert "--strict" in args and "--deep" in args
        assert any(f'certificate leaf[subject.OU] = "{TEAM}"' in arg for arg in args)
        return int(scenario == "invalid" or
                   (scenario == "invalid-inner" and args[-1].endswith(".app")))
    if tool == "spctl":
        source = "Local Policy" if scenario == "local" else "Notarized Developer ID"
        sys.stdout.buffer.write(plistlib.dumps({
            "assessment:authority": {"assessment:authority:source": source},
            "assessment:verdict": scenario != "denied",
        }))
        return int(scenario == "policy-error")
    if tool == "hdiutil":
        if scenario == "busy":
            # Simulate an unremovable mount point without leaking a real disk.
            if args[0] == "attach":
                (Path(args[args.index("-mountrandom") + 1]) / "busy").mkdir()
                return 0
            return 1
        if scenario == "partial":
            if args[0] == "attach":
                sys.stdout.buffer.write(plistlib.dumps({
                    "system-entities": [{"dev-entry": "/dev/disk999999"}],
                }))
                return 1
            assert args[-1] == "/dev/disk999999"
            return 0
        subprocess.run(["/usr/bin/hdiutil", *args], check=True)
        if args[0] == "attach":
            mount = Path(args[args.index("-mountrandom") + 1])
            volumes = list(mount.iterdir())
            assert len(volumes) == (2 if scenario == "multi" else 1)
            for volume in volumes:
                assert volume.is_mount() and os.statvfs(volume).f_flag & os.ST_RDONLY
            with open(os.environ["TRACE"], "a") as f:
                print(json.dumps(["mounted", *map(str, volumes)]), file=f)
            if scenario == "interrupt":
                os.kill(int(os.environ["ADAPTER_PID"]), signal.SIGTERM)
        return 0
    assert tool == "open"
    if scenario == "cancel":
        os.kill(int(os.environ["ADAPTER_PID"]), signal.SIGINT)
    return 1 if scenario == "launch-error" else 0


def instrument(real):
    # Leave Apple signature tools intact in the unsigned fixture tests.
    script = "export ADAPTER_PID=$$\n" + SCRIPT
    tools = ["/usr/bin/open", "/usr/bin/hdiutil"]
    if not real:
        tools += ["/usr/sbin/pkgutil", "/usr/bin/codesign", "/usr/sbin/spctl"]
    for tool in tools:
        command = shlex.join([sys.executable, str(Path(__file__).resolve()), Path(tool).name])
        assert tool + " " in script
        script = script.replace(tool + " ", command + " ")
    return script.replace("/bin/sleep ", "true ")


def two_volumes(root):
    # Build a two-partition MBR fixture entirely in files, never writing to
    # device nodes. Give each volume a distinct filesystem UUID.
    data = bytearray(8 * 512)
    data[510:512] = b"\x55\xaa"
    for i in range(2):
        part = root / f"part{i}.dmg"
        subprocess.run(["/usr/bin/hdiutil", "create", "-quiet", "-size", "4m",
                        "-layout", "NONE", "-fs", "HFS+", "-volname", f"Test {i}",
                        part], check=True)
        volume = part.read_bytes()
        struct.pack_into("<B3xB3xII", data, 446 + 16 * i, 0, 0xAF, len(data) // 512,
                         len(volume) // 512)
        data.extend(volume)
    path = root / "multi.dmg"
    path.write_bytes(data)
    return path


def exercise(root):
    members = root / "members"
    members.mkdir()
    (members / APP).mkdir()
    (members / "Alias.app").symlink_to(APP)
    pkg, dmg = root / "payload.pkg", root / "payload.dmg"
    subprocess.run(["/usr/bin/pkgbuild", "--nopayload", "--identifier", "dev.rhun.test",
                    "--version", "1", pkg], check=True)
    shutil.copyfile(pkg, members / PKG)
    subprocess.run(["/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", members,
                    "-fs", "HFS+", "-format", "UDZO", "-volname", "Rhun Test",
                    "-size", "4m", dmg], check=True)
    mount, trace = root / "image", root / "trace"

    def check(payload, status, member="", *, launch=False, scenario="", real=False,
              opened=False):
        trace.write_text("")
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        cmd = ["/bin/sh", "-c", instrument(real), "stage", str(payload),
               payload.suffix[1:], TEAM, member, "launch" if launch else "verify",
               "0" * 64 if scenario == "tampered" else digest]
        result = subprocess.run(cmd, timeout=60, capture_output=True, text=True,
                                env={"TRACE": str(trace), "SCENARIO": scenario})
        calls = [json.loads(line) for line in trace.read_text().splitlines()]
        assert result.returncode == status, (result, calls)
        if scenario == "busy":
            assert sum(c[:2] == ["hdiutil", "detach"] for c in calls) == 3
            (mount / "busy").rmdir()
            mount.rmdir()
        assert not mount.exists(), calls
        volumes = [Path(v) for c in calls if c[0] == "mounted" for v in c[1:]]
        assert all(v.parent == mount for v in volumes)
        if scenario == "multi":
            assert len(volumes) == 2
        if scenario == "partial":
            assert calls[-1] == ["hdiutil", "detach", "-quiet", "/dev/disk999999"]
        expected = ["open", "-n", "-W", "-a"]
        target = volumes[0] / member if volumes else payload
        if target.suffix == ".pkg":
            expected.append(INSTALLER)
        expected.append(str(target))
        assert [c for c in calls if c[0] == "open"] == ([expected] if opened else []), calls
        return [c for c in calls if c[0] != "mounted"]

    for payload, member in [(pkg, ""), (dmg, APP)]:
        check(payload, 1, member, real=True)
        for failure in ("invalid", "denied", "local", "policy-error", "tampered"):
            calls = check(payload, 1, member, launch=True, scenario=failure)
            assert all(c[0] != "hdiutil" for c in calls)

    check(pkg, 1, launch=True, scenario="wrong-team")
    check(pkg, 0)
    check(pkg, 0, launch=True, opened=True)
    check(pkg, 2, launch=True, opened=True, scenario="launch-error")
    check(pkg, 3, launch=True, opened=True, scenario="cancel")
    check(dmg, 1, "../" + APP, launch=True)
    check(dmg, 1, "Alias.app", launch=True)
    check(dmg, 1, PKG, launch=True, scenario="wrong-team")
    check(dmg, 1, APP, launch=True, scenario="invalid-inner")
    calls = check(dmg, 0, APP)
    assert [c[0] for c in calls] == [
        "codesign", "spctl", "hdiutil", "codesign", "spctl", "hdiutil"]
    assert "context:primary-signature" in calls[1] and "execute" in calls[4]
    check(dmg, 0, APP, launch=True, opened=True)
    check(dmg, 0, PKG, launch=True, opened=True)
    check(dmg, 2, APP, launch=True, opened=True, scenario="launch-error")
    check(dmg, 3, APP, launch=True, scenario="interrupt")
    check(dmg, 3, APP, launch=True, opened=True, scenario="cancel")
    check(dmg, 4, APP, launch=True, scenario="busy")
    check(dmg, 1, APP, launch=True, scenario="partial")
    check(two_volumes(root), 1, APP, launch=True, scenario="multi")
    print("Verified macOS publisher checks, GUI handoff, cancellation and image cleanup")


if __name__ == "__main__":
    if len(sys.argv) > 1:
        sys.exit(stand_in(*sys.argv[1:]))
    workspace = Path(mkdtemp(prefix="installer test ' ")).resolve()
    try:
        exercise(workspace)
    finally:
        image = workspace / "image"
        if image.exists():
            for volume in sorted(image.iterdir()):
                if volume.is_mount():
                    subprocess.run(["/usr/bin/hdiutil", "detach", volume], check=True)
            image.rmdir()
        shutil.rmtree(workspace)
