"""Rhun packaging rules for POSIX execution platforms."""

_BUILDER = attr.label(
    doc = "Trusted Cosmopolitan rhun.exe file.",
    allow_single_file = True,
    cfg = "exec",
    mandatory = True,
)
_DESCRIPTOR = attr.label(
    doc = "Release descriptor, typically a .rhun file.",
    allow_single_file = True,
    mandatory = True,
)
_PUBLIC_KEY = attr.label(
    doc = "Binary OpenPGP public key.",
    allow_single_file = True,
    mandatory = True,
)

# The APE bootstrap needs an executable and a private, writable loader cache.
# A copy also accommodates source files without the executable bit.
_BOOTSTRAP = """
set -eu
export PATH=/usr/bin:/bin
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work"
cp "$1" "$work/rhun.exe"
chmod 700 "$work/rhun.exe"
shift
rhun() { /bin/sh "$work/rhun.exe" "$@"; }
"""

def _run(ctx, mnemonic, inputs, suffix, command):
    output = ctx.actions.declare_file(ctx.label.name + suffix)
    args = ctx.actions.args()
    args.add(ctx.file.builder, format = "./%s")
    args.add_all(inputs, format_each = "./%s")
    args.add(output)
    ctx.actions.run_shell(
        inputs = inputs,
        tools = [ctx.file.builder],
        outputs = [output],
        arguments = [args],
        command = _BOOTSTRAP + command,
        mnemonic = mnemonic,
        progress_message = "Rhun packaging %{label}",
    )
    return [DefaultInfo(files = depset([output]))]

def _installer(ctx):
    return _run(ctx, "RhunBuild", [ctx.file.descriptor], ".exe", 'rhun "$@"')

rhun_installer = rule(
    implementation = _installer,
    doc = "Build an unsigned installer named <name>.exe.",
    attrs = {
        "builder": _BUILDER,
        "descriptor": _DESCRIPTOR,
    },
)

def _prepare(ctx):
    return _run(ctx, "RhunPrepare", [ctx.file.public_key, ctx.file.descriptor], ".run", 'rhun --prepare "$@"')

rhun_prepare = rule(
    implementation = _prepare,
    doc = "Prepare <name>.run for an external OpenPGP signing step.",
    attrs = {
        "builder": _BUILDER,
        "descriptor": _DESCRIPTOR,
        "public_key": _PUBLIC_KEY,
    },
)

def _seal(ctx):
    return _run(
        ctx,
        "RhunSeal",
        [ctx.file.public_key, ctx.file.prepared, ctx.file.signature],
        ".exe",
        """rhun --seal "$1" "$2" "$3" "$work/installer.exe"
rhun --verify "$1" "$work/installer.exe"
cp "$work/installer.exe" "$4"
""",
    )

rhun_seal = rule(
    implementation = _seal,
    doc = "Build and verify a signed installer named <name>.exe.",
    attrs = {
        "builder": _BUILDER,
        "prepared": attr.label(
            doc = "Exact .run bytes produced by rhun_prepare.",
            allow_single_file = True,
            mandatory = True,
        ),
        "public_key": _PUBLIC_KEY,
        "signature": attr.label(
            doc = "Detached binary OpenPGP signature over prepared.",
            allow_single_file = True,
            mandatory = True,
        ),
    },
)

def _verify(ctx):
    return _run(
        ctx,
        "RhunVerify",
        [ctx.file.public_key, ctx.file.installer],
        ".verified",
        """rhun --verify "$1" "$2" > "$work/result"
cp "$work/result" "$3"
""",
    )

rhun_verify = rule(
    implementation = _verify,
    doc = "Verify a signed installer and emit <name>.verified on success.",
    attrs = {
        "builder": _BUILDER,
        "installer": attr.label(
            doc = "Previously sealed installer to check.",
            allow_single_file = True,
            mandatory = True,
        ),
        "public_key": _PUBLIC_KEY,
    },
)
