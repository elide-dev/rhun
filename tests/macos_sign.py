"""Exercise the macOS publisher without a Developer ID, network or Apple account."""

import os
from pathlib import Path
import plistlib
import shlex
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory, mkdtemp
from zipfile import ZipFile


SCRIPT = Path(__file__).resolve().parents[1].joinpath("scripts/macos/sign.sh").read_text()
BUNDLE = "dev.rhun.test"
IDENTITY = "Developer ID Application: R&D's Example, Inc. (A23456789Z)"
PROFILE = "Example's Notary $(touch BAD)"
NAME = "R&D's $(touch BAD) Installer"


def stand_in(tool, *args):
    """Only the test's in-memory script calls these doubles."""
    scenario = os.environ["SCENARIO"]
    target = Path(args[-1])
    if tool == "codesign":
        image = target.suffix == ".dmg"
        identifier = BUNDLE + (".dmg" if image else "")
        if "--sign" in args:
            assert args[args.index("--sign") + 1] == IDENTITY and "--timestamp" in args
            assert args[args.index("--identifier") + 1] == identifier
            assert ("runtime" in args) != image
            event = "sign-image" if image else "sign"
        else:
            assert {"--verify", "--strict", "--all-architectures"} <= set(args)
            requirement = args[-2]
            assert requirement.startswith(f'-R=identifier "{identifier}" and anchor apple generic')
            assert "certificate 1[field.1.2.840.113635.100.6.2.6]" in requirement
            assert "certificate leaf[field.1.2.840.113635.100.6.1.13]" in requirement
            assert 'certificate leaf[subject.OU] = "A23456789Z"' in requirement
            if "--check-notarization" in args:
                assert requirement.endswith(" and notarized")
                event = "online"
            else:
                event = "verify-image" if image else "verify"
    elif tool == "xcrun" and args[0] == "notarytool":
        assert args[1] == "submit" and "--wait" in args and "--timeout" in args
        assert args[args.index("--keychain-profile") + 1] == PROFILE
        assert args[args.index("--output-format") + 1] == "plist"
        path = Path(args[2])
        if path.suffix == ".zip":
            with ZipFile(path) as submission:
                assert os.environ["MEMBER"] in submission.namelist()
            event = "submit"
        else:
            assert path.suffix == ".dmg" and path.is_file()
            event = "submit-image"
        if scenario == "interrupt":
            os.kill(int(os.environ["PUBLISHER_PID"]), signal.SIGTERM)
        if scenario == "collision":
            Path(os.environ["OUTPUT"]).mkdir()
        status = "Invalid" if scenario == "rejected-" + event else "Accepted"
        response = {} if scenario == "missing-status" else {"status": status}
        sys.stdout.buffer.write(plistlib.dumps(response))
    elif tool == "xcrun":
        assert args[0] == "stapler" and args[1] in ("staple", "validate")
        assert target.suffix in (".app", ".dmg")
        event = args[1] + ("-image" if target.suffix == ".dmg" else "")
    elif tool == "hdiutil":
        assert args[0] == "create" and "UDZO" in args
        source = Path(args[args.index("-srcfolder") + 1])
        assert [p.name for p in source.iterdir()] == [NAME + ".app"]
        target.touch()
        event = "create"
    elif tool == "spctl":
        assert {"--assess", "--ignore-cache", "--no-cache", "--raw"} <= set(args)
        if target.suffix == ".dmg":
            assert "open" in args and "context:primary-signature" in args
            event = "assess-image"
        else:
            assert "execute" in args and target.suffix == ".app"
            event = "assess"
        source = "Local Policy" if scenario == "local" else "Notarized Developer ID"
        sys.stdout.buffer.write(plistlib.dumps({
            "assessment:authority": {"assessment:authority:source": source},
            "assessment:verdict": scenario != "denied",
        }))
    else:
        assert tool == "syspolicy_check" and args[0] == "distribution"
        event = "policy"
    with open("trace", "a") as f:
        print(event, file=f)
    return int(scenario == "fail-" + event)


def instrument():
    script = "export PUBLISHER_PID=$$\n" + SCRIPT
    for tool in ("/usr/bin/codesign", "/usr/bin/xcrun", "/usr/sbin/spctl",
                 "/usr/bin/syspolicy_check", "/usr/bin/hdiutil"):
        command = shlex.join([sys.executable, str(Path(__file__).resolve()), Path(tool).name])
        # Preserve the optional availability check on pre-Sonoma macOS.
        suffix = " distribution " if tool.endswith("syspolicy_check") else " "
        assert tool + suffix in script
        script = script.replace(tool + suffix, command + suffix)
    return script


def verify(path, kind):
    identifier = BUNDLE + (".dmg" if kind == "dmg" else "")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--all-architectures",
                    f'-R=identifier "{identifier}"', path], check=True)
    if kind == "dmg":
        # Keep the mount outside the recursively cleaned test directory.
        mount = Path(mkdtemp())
        try:
            subprocess.run(["/usr/bin/hdiutil", "attach", "-quiet", "-readonly",
                            "-nobrowse", "-noautoopen", "-mountpoint", mount, path], check=True)
            assert mount.is_mount() and os.statvfs(mount).f_flag & os.ST_RDONLY
            verify(mount / (NAME + ".app"), "app")
        finally:
            if mount.is_mount():
                subprocess.run(["/usr/bin/hdiutil", "detach", "-quiet", mount], check=True)
            if mount.exists():
                mount.rmdir()
        return
    if kind == "app":
        plist = plistlib.loads((path / "Contents/Info.plist").read_bytes())
        assert plist["CFBundlePackageType"] == "APPL" and plist["CFBundleIdentifier"] == BUNDLE
        assert plist["CFBundleName"] == plist["CFBundleDisplayName"] == NAME
        assert plist["CFBundleExecutable"] == "Installer"
        path = path / "Contents/MacOS/Installer"
    assert path.stat().st_mode & 0o777 == 0o755
    for arch in ("arm64", "x86_64"):
        result = subprocess.run(["/usr/bin/codesign", "--display", "--arch", arch,
                                 "--verbose=2", path], capture_output=True, text=True, check=True)
        assert "Signature=adhoc" in result.stderr and "runtime" in result.stderr
    subprocess.run([path], check=True)


def exercise(root):
    fixture = root / "test fixture"
    source = root / "main.c"
    source.write_text("int main(void) { return 0; }\n")
    clang = ["/usr/bin/clang", "-arch", "x86_64", "-arch", "arm64",
             "-mmacosx-version-min=12.0", source, "-o"]
    subprocess.run([*clang, fixture], check=True)
    fixture.chmod(0o600)  # Same private input mode as the portable builder.
    original = fixture.read_bytes()
    trace = root / "trace"
    doubles = instrument()

    def check(name, *, scenario=None, ok=False, identity=IDENTITY, profile=PROFILE,
              bundle=BUNDLE, src=fixture):
        real = scenario is None
        if real:
            identity = profile = "-"
        output = root / name
        trace.write_text("")
        member = NAME + ".app/Contents/MacOS/Installer" if name.endswith((".app", ".dmg")) else name
        command = ["/bin/sh", "-c", SCRIPT if real else doubles, "installer",
                   src.name, name, bundle, identity, profile]
        result = subprocess.run(command, cwd=root, capture_output=True, text=True, timeout=60,
                                env=dict(os.environ, SCENARIO=scenario or "", MEMBER=member,
                                         OUTPUT=str(output), PATH="/nonexistent"))
        assert (result.returncode == 0) == ok, (name, scenario, result.stderr)
        assert not list(root.glob(".rhun.*")) and not (root / "BAD").exists()
        assert fixture.read_bytes() == original
        if ok:
            assert output.exists()
        elif scenario != "collision":
            assert not os.path.lexists(output)
        events = trace.read_text().splitlines()
        if scenario and scenario.startswith("fail-"):
            assert events[-1] == scenario[5:], (scenario, events, result.stderr)
        return events

    for kind, suffix in (("cli", ""), ("app", ".app"), ("dmg", ".dmg")):
        check(NAME + suffix, ok=True)
        verify(root / (NAME + suffix), kind)
    for name in (NAME, NAME + ".app", NAME + ".dmg", "alias"):
        path = root / name
        if name == "alias":
            path.symlink_to("uncreated")
        before = path.lstat()
        result = subprocess.run(["/bin/sh", "-c", SCRIPT, "installer", fixture, path,
                                 BUNDLE, "-", "-"], capture_output=True)
        assert result.returncode and path.lstat() == before
    plist = root / (NAME + ".app") / "Contents/Info.plist"
    plist.write_bytes(plist.read_bytes().replace(BUNDLE.encode(), b"dev.rhun.fake"))
    result = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", plist.parents[1]],
                            capture_output=True)
    assert result.returncode
    for identity, profile in (("-", PROFILE), (IDENTITY, "-"), ("", ""), (IDENTITY, "--force"),
                              ("Developer ID Installer: Other (A23456789Z)", PROFILE),
                              (IDENTITY.replace("A234", "a234"), PROFILE)):
        assert not check("bad", scenario="", identity=identity, profile=profile)
    for bundle in ("", "invalid", "in..valid", 'bad.id" or true'):
        assert not check("bad", scenario="", bundle=bundle)
    for name in ("bad\nname", ".app", "bad:name.dmg", "-bad.app"):
        assert not check(name)
    thin = root / "thin"
    subprocess.run(["/usr/bin/lipo", fixture, "-thin", "arm64", "-output", thin], check=True)
    library = root / "lib.dylib"
    subprocess.run([*clang, library, "-dynamiclib"], check=True)
    for src in (source, thin, library):
        check("bad", src=src)

    # Move real outputs aside and check publisher sequencing and failure handling.
    for suffix in ("", ".app", ".dmg"):
        (root / (NAME + suffix)).rename(root / ("local" + suffix))
    app = NAME + ".app"
    image = NAME + ".dmg"
    for scenario in ("fail-sign", "fail-verify", "fail-submit", "rejected-submit",
                     "missing-status", "interrupt", "fail-staple", "fail-validate",
                     "fail-assess", "local", "denied"):
        events = check(app, scenario=scenario)
        if scenario in ("rejected-submit", "fail-submit", "missing-status", "interrupt"):
            assert events[-1] == "submit"
    check(app, scenario="collision")
    assert not list((root / app).iterdir())
    (root / app).rmdir()
    check(NAME, scenario="fail-online")
    check(image, scenario="rejected-submit-image")
    check(image, scenario="fail-validate-image")
    check(image, scenario="fail-assess-image")
    signed = ["sign", "verify", "submit"]
    stapled = [*signed, "staple", "validate", "verify", "assess"]
    if Path("/usr/bin/syspolicy_check").is_file():
        stapled.append("policy")
        check(app, scenario="fail-policy")
    assert check(NAME, scenario="", ok=True) == [*signed, "online"]
    assert check(app, scenario="", ok=True) == stapled
    assert check(image, scenario="", ok=True) == [
        *stapled, "create", "sign-image", "verify-image", "submit-image",
        "staple-image", "validate-image", "verify-image", "assess-image",
    ]


if __name__ == "__main__":
    if len(sys.argv) > 1:
        sys.exit(stand_in(*sys.argv[1:]))
    with TemporaryDirectory(prefix="macOS signing ") as directory:
        exercise(Path(directory).resolve())
    print("macOS signing, packaging, notarization policy and cleanup passed")
