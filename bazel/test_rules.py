"""Exercise the public rules from a temporary consumer module after mise run build."""
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

REPO = Path(__file__).resolve().parents[1]
BUILD = """
load("@rhun//bazel:defs.bzl", "rhun_installer", "rhun_prepare", "rhun_seal", "rhun_verify")
rhun_installer(name = "dev", builder = "rhun.exe", descriptor = "my release.rhun")
rhun_prepare(name = "draft", builder = "rhun.exe", public_key = "key.gpg",
             descriptor = "my release.rhun")
rhun_seal(name = "signed", builder = "rhun.exe", public_key = "key.gpg",
          prepared = ":draft", signature = "draft.sig")
rhun_verify(name = "check", builder = "rhun.exe", public_key = "key.gpg",
            installer = ":signed")
rhun_verify(name = "check_modified", builder = "rhun.exe", public_key = "key.gpg",
            installer = "modified.exe")
"""


def test(root, keys):
    def bazel(*labels, ok=True):
        result = subprocess.run(["bazel", "--batch", "--ignore_all_rc_files",
                                 f"--output_base={root.parent / 'cache'}", "build",
                                 "--lockfile_mode=off", *labels], cwd=root,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert (result.returncode == 0) == ok, result.stdout
        return result.stdout

    def gpg(*args):
        return subprocess.check_output(["gpg", "--no-options", "--homedir", keys,
                                        "--batch", *args], stderr=subprocess.PIPE)

    # The private signing key stays outside the Bazel workspace and actions.
    gpg("--pinentry-mode", "loopback", "--passphrase", "", "--quick-generate-key",
        "Rhun Bazel test <test@example.invalid>", "rsa2048", "sign", "0")
    (root / "key.gpg").write_bytes(gpg("--export"))
    (root / "MODULE.bazel").write_text(
        'module(name = "consumer")\nbazel_dep(name = "rhun")\n'
        f'local_path_override(module_name = "rhun", path = {json.dumps(str(REPO))})\n')
    (root / "BUILD.bazel").write_text(BUILD)
    shutil.copyfile(REPO / "build/rhun.exe", root / "rhun.exe")
    shutil.copyfile(REPO / "examples/elide.rhun", root / "my release.rhun")
    out = root / "bazel-bin"
    bazel("//:dev", "//:draft")
    assert (out / "dev.exe").read_bytes() == (REPO / "build/elide-install.exe").read_bytes()
    gpg("--digest-algo", "SHA256", "--output", root / "draft.sig",
        "--detach-sign", out / "draft.run")
    bazel("//:check")
    assert "Verified stage" in (out / "check.verified").read_text()
    (root / "modified.exe").write_bytes((out / "signed.exe").read_bytes() + b"tamper")
    error = bazel("//:check_modified", ok=False)
    assert "installer integrity check failed" in error, error
    assert not (out / "check_modified.verified").exists()


with TemporaryDirectory() as tmp:
    root, keys = Path(tmp) / "consumer", Path(tmp) / "keys"
    root.mkdir()
    keys.mkdir(mode=0o700)
    try:
        test(root, keys)
    finally:
        subprocess.run(["gpgconf", "--homedir", keys, "--kill", "gpg-agent"], check=True)
print("Rhun Bazel rule tests passed")
