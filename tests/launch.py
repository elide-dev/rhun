"""Exercise a published shell launcher locally after mise run container."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import ssl
import subprocess
from tempfile import TemporaryDirectory
import threading
import zipfile

from test import ARCH, BUILDER, OS, run
from transport import certificates


def check():
    signed = BUILDER.parent / "demo-signed"
    installer = signed / "elide-install.exe"
    run(BUILDER, "--verify", signed / "release.gpg", installer)
    version = Path("examples/elide.rhun").read_text().split()[1]
    archive = BUILDER.parent / "assets" / version / f"elide.{OS}-{ARCH}.zip"
    if not archive.is_file():
        raise SystemExit(f"Missing host archive {archive}")

    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        home, public = root / "home", root / "public"
        home.mkdir()
        prefix = f"products/elide/{version}"
        (public / prefix).parent.mkdir(parents=True)
        certificates(root)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        # Exercise the bootstrap's minimum TLS version with stock macOS curl.
        tls.minimum_version = tls.maximum_version = ssl.TLSVersion.TLSv1_2
        tls.load_cert_chain(root / "server.pem", root / "key.pem")
        # Keep the CA, its private key and the software ZIP outside the server.
        handler = partial(SimpleHTTPRequestHandler, directory=str(public))
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            base = f"https://localhost:{server.server_port}"
            run(BUILDER, "--bootstrap", base, prefix, installer, public / prefix)
            env = dict(HOME=str(home), TMPDIR=str(home), PATH=os.environ["PATH"],
                       CURL_CA_BUNDLE=str(root / "ca.pem"), NO_PROXY="*")

            def launch(*args):
                return subprocess.check_output([
                    "bash", "-o", "pipefail", "-c",
                    """curl -qfsSL --proto '=https' --tlsv1.2 --retry 3 "$1" |
                       sh -s -- --require-attestation "${@:2}" """,
                    "launcher", f"{base}/{prefix}/install.sh", *args,
                ], env=env, timeout=180)

            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                plan = json.loads(launch("--plan", "--json"))
                assert plan["trusted_attestation"] and not list(home.iterdir())
                dest = home / "elide"
                launch("--prefix", dest, "--archive", archive, "--no-path")
            finally:
                server.shutdown()
                thread.join()
        assert set(home.iterdir()) == {dest}, list(home.iterdir())
        with zipfile.ZipFile(archive) as z:
            expected = {name.rstrip("/") for name in z.namelist()}
        expected |= {str(p) for name in expected for p in Path(name).parents if str(p) != "."}
        expected.add(".elide-manifest")
        actual = {str(p.relative_to(dest)) for p in dest.rglob("*")}
        assert expected == actual, (expected - actual, actual - expected)
        print(f"Verified a piped TLS 1.2 bootstrap with {len(actual)} paths and no extra state")


if __name__ == "__main__":
    check()
