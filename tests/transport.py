"""Offline TLS and proxy checks with a disposable CA and a real APE installer."""
from contextlib import contextmanager
import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import os
from pathlib import Path
import select
import signal
import socket
import ssl
import subprocess
from tempfile import TemporaryDirectory
import threading
import unittest
import zipfile

from test import ARCH, OS, BUILDER, run


def fixture_builder(root, *make_args, serial=False):
    # Use the same sources and pinned libraries, but build the fixture in an
    # isolated tree. The production root bundle and binaries stay untouched.
    repo = BUILDER.parent.parent
    build = root / "build"
    build.mkdir()
    (build / "ca.pem").symlink_to(root / "ca.pem")
    if serial:
        import shutil
        shutil.copytree(repo / "src", root / "src")
        pipeline = root / "src/pipeline.zig"
        source = pipeline.read_text()
        assert source.count("const lookahead = 3;") == 1
        pipeline.write_text(source.replace("const lookahead = 3;", "const lookahead = 0;"))
    else:
        (root / "src").symlink_to(repo / "src")
    (root / "scripts").symlink_to(repo / "scripts")
    for path in [repo / "build/tls", repo / "build/xz", repo / "build/zstd",
                 repo / "build/deflate", repo / "build/zlib-ng", repo / "build/hash", *repo.glob("build/curl-*/")]:
        (build / path.name).symlink_to(path)
    subprocess.run(["make", "-s", "MACOS=0", "-f", repo / "Makefile", "-o", "build/deps",
                    *make_args, "build/rhun.exe"], cwd=root, check=True)
    return build / "rhun.exe"


def certificates(root, extra_hosts=()):
    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=root, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-subj", "/CN=Rhun test root", "-keyout", "root.key", "-out", "ca.pem",
            "-addext", "basicConstraints=critical,CA:TRUE")
    openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost",
            "-keyout", "key.pem", "-out", "server.csr")
    (root / "ext").write_text("subjectAltName=DNS:localhost" + "".join(f",DNS:{h}" for h in extra_hosts) + "\n")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey",
            "root.key", "-CAcreateserial", "-days", "1", "-extfile", "ext",
            "-out", "server.pem")


class Handler(BaseHTTPRequestHandler):
    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError):
            # Another failed range can cancel this connection mid-request.
            pass

    def log_message(self, *args):
        pass

    def do_GET(self):
        version = self.connection.version() if isinstance(self.connection, ssl.SSLSocket) else None
        self.server.requests.append((version, self.headers))
        if self.path == "/stall":
            if len(self.server.requests) >= 2:
                self.server.ready.set()
            self.server.release.wait(15)
            return
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", self.server.location)
            self.end_headers()
            return
        data = self.server.payload
        if "Range" in self.headers:
            lo, hi = map(int, self.headers["Range"].removeprefix("bytes=").split("-"))
            if self.path == "/bad-range":
                lo = hi = 0
            self.send_response(206)
            if self.path == "/duplicate-range":
                self.send_header("Content-Range", f"bytes 0-0/{len(data)}")
            self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(data)}")
            data = data[lo:hi + 1]
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_CONNECT(self):
        if self.path != f"localhost:{self.server.origin}" and not (
                getattr(self.server, "github", False) and self.path == "api.github.com:443"):
            self.send_error(403)
            return
        self.server.requests.append((self.path, self.headers))
        with socket.create_connection(("127.0.0.1", self.server.origin), 5) as remote:
            self.send_response(200)
            self.end_headers()
            sockets = [self.connection, remote]
            while active := select.select(sockets, [], [], 5)[0]:
                for source in active:
                    block = source.recv(65536)
                    if not block:
                        return
                    dest = remote if source is self.connection else self.connection
                    dest.sendall(block)


@contextmanager
def serve(root, tls=ssl.TLSVersion.TLSv1_3, handler=None, **attributes):
    with ThreadingHTTPServer(("127.0.0.1", 0), handler or Handler) as server:
        if tls:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = context.maximum_version = tls
            context.load_cert_chain(root / "server.pem", root / "key.pem")
            server.socket = context.wrap_socket(server.socket, server_side=True)
        server.requests = []
        server.__dict__.update(attributes)
        scheme = "https" if tls else "http"
        server.url = f"{scheme}://localhost:{server.server_port}"
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join()


class Transport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = TemporaryDirectory(dir=BUILDER.parent)
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        certificates(cls.root, ("api.github.com",))
        cls.builder = fixture_builder(cls.root)
        cls.file = b"rhun" * 40000
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as payload:
            payload.writestr("bin/tool", cls.file)
        cls.payload = buf.getvalue()

    def install(self, url, *flags, ok=True, builder=None, **env):
        with TemporaryDirectory(dir=self.root) as tmp:
            dest = Path(tmp) / "install"
            release = Path(tmp) / "release"
            setup = Path(tmp) / "setup.exe"
            release.write_text(f"Example 1 39\n{OS} {ARCH} base default zip "
                               f"{len(self.payload)} {hashlib.sha256(self.payload).hexdigest()} "
                               f"{url}\n")
            run(builder or self.builder, release, setup)
            clean = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
            result = subprocess.run(["sh", setup, "--prefix", dest, "--jobs", "2", *flags],
                                    text=True, capture_output=True, timeout=20, env={**clean, **env}, cwd=tmp)
            output = result.stdout + result.stderr
            self.assertEqual(result.returncode == 0, ok, output)
            self.assertNotIn("SECRET", output)
            self.assertFalse(list(Path(tmp).glob("install.install-*")))
            if ok and "--plan" not in flags:
                self.assertEqual((dest / "bin/tool").read_bytes(), self.file)
            else:
                self.assertFalse(dest.exists())
            if ok and "--preserve-installer" in flags:
                self.assertEqual((Path(tmp) / "app.zip").read_bytes(), self.payload)
            self.assertFalse((Path(tmp) / ".profile").exists())
            if "--events=jsonl-v2" in flags:
                self.assertNotIn(url, result.stdout)
                return [json.loads(line) for line in result.stdout.splitlines()]
            return output

    def test_github_auth_and_cache(self):
        # A disposable CA and loopback CONNECT proxy test the real libcurl
        # redirect policy. No DNS or live service is involved.
        class Asset(Handler):
            def do_GET(self):
                if self.path.startswith("/repos/"):
                    self.server.requests.append(("api", self.headers))
                    self.send_response(302)
                    self.send_header("Location", self.server.url + "/tool.zip?sig=SECRET")
                    self.end_headers()
                else:
                    super().do_GET()

        with TemporaryDirectory(dir=self.root) as tmp, serve(self.root, handler=Asset, payload=self.payload) as origin, \
                serve(self.root, None, origin=origin.server_port, github=True) as proxy:
            work = Path(tmp)
            desc, app = work / "release", work / "install.exe"
            digest = hashlib.sha256(self.payload).hexdigest()
            primary = origin.url + "/custom.zip"
            github = "https://api.github.com/repos/example/project/releases/assets/12345"
            row = f"Example 1 39\n{OS} {ARCH} base default zip {len(self.payload)} {digest} {primary}\n"
            desc.write_text(row + f"github {github}\n")
            run(self.builder, desc, app)
            for alt in (github.replace(".com/", ".com.evil/"), github + "?token=SECRET",
                        github + "\ngithub " + github):
                desc.write_text(row + "github " + alt + "\n")
                run(self.builder, desc, work / "bad", ok=False)

            def install(name, source, *args, error=None):
                dest = work / name
                env = dict(os.environ, RUNNER_TOOL_CACHE=tmp, GITHUB_TOKEN="SECRET")
                result = subprocess.run(["sh", app, "--proxy", proxy.url, "--jobs=1",
                                         "--prefix", dest, "--events=jsonl-v2", "--no-telemetry", *args],
                                        capture_output=True, text=True, timeout=30, env=env, cwd=work)
                self.assertNotIn("SECRET", result.stdout + result.stderr)
                events = [json.loads(line) for line in result.stdout.splitlines()]
                self.assertEqual([e["source"] for e in events if e["event"] == "selection"], [source])
                transfer, = [e for e in events if "transfer_mode" in e]
                self.assertEqual(transfer["transfer_mode"], "read" if source == "cache" else "full")
                self.assertEqual((transfer["range_count"], transfer["retries"]), (0, 0))
                self.assertIsNone(transfer["transport_error"])
                self.assertEqual(events[-1]["error"], error)
                self.assertEqual(result.returncode == 0, not error)
                self.assertEqual(dest.exists(), not error)
                if error is None:
                    self.assertEqual((dest / "bin/tool").read_bytes(), self.file)
                return [e["phase"] for e in events if e["event"] == "start"]

            install("custom", "cdn")
            self.assertEqual(len(origin.requests), 1)
            self.assertNotIn("Authorization", origin.requests[0][1])
            install("github", "github", "--github", "--tool-cache")
            self.assertEqual(len(origin.requests), 3)
            self.assertEqual(origin.requests[1][1]["Authorization"], "Bearer SECRET")
            self.assertEqual(origin.requests[1][1]["Accept"], "application/octet-stream")
            self.assertNotIn("Authorization", origin.requests[2][1])
            self.assertTrue(all("Authorization" not in headers for _, headers in proxy.requests))
            hits = install("cached", "cache", "--tool-cache")
            self.assertIn("read", hits)
            self.assertNotIn("download", hits)
            cache = work / "rhun-archives-v1" / digest
            self.assertEqual(cache.read_bytes(), self.payload)
            cache.write_bytes(b"!" + self.payload[1:])
            failed = install("bad-cache", "cache", "--tool-cache", error="verify")
            self.assertNotIn("extract", failed)
            self.assertEqual(len(origin.requests), 3)

            install("kept", "github", "--github", "--preserve-installer")
            self.assertEqual((work / "custom.zip").read_bytes(), self.payload)
            self.assertFalse((work / "12345").exists())
            install("constrained", "github", "--github", "--allow-origin=https://api.github.com",
                    "--allow-origin=" + origin.url)
            self.assertEqual(origin.requests[-2][0], "api")
            self.assertEqual(origin.requests[-2][1]["Accept"], "application/octet-stream")
            self.assertTrue(all("Authorization" not in h for _, h in origin.requests[-2:]))

    def test_keep_download(self):
        with serve(self.root, payload=self.payload) as origin:
            self.install(origin.url + "/app.zip", "--preserve-installer")
            self.install(origin.url + "/app.zip?download=1", "--preserve-installer")
            self.install(origin.url + "/.profile", "--preserve-installer", ok=False)
            self.install(origin.url + "/release", "--preserve-installer", ok=False)

    def test_origin_policy_redirects(self):
        class Redirect(Handler):
            def do_GET(self):
                if self.path not in ("/start", "/next"):
                    return super().do_GET()
                self.server.requests.append((self.path, self.headers))
                self.send_response(307 if self.path == "/start" else 302)
                self.send_header("Location", "next" if self.path == "/start" else self.server.location)
                self.end_headers()
                self.wfile.write(b"do not hash this body")

        with serve(self.root, handler=Redirect, payload=self.payload) as start, \
                serve(self.root, payload=self.payload) as other:
            allow = "--allow-origin=" + start.url
            url = start.url + "/start"
            # Check a chain, including a relative redirect, before contacting
            # the host on the other port. No retry as an unrestricted full GET.
            start.location = other.url + "/asset?sig=SECRET"
            rows = self.install(url, allow, "--events=jsonl-v2", ok=False)
            transfer, = [e for e in rows if "transfer_mode" in e]
            self.assertEqual((transfer["transport_error"], transfer["retries"]), ("policy", 0))
            self.assertFalse(other.requests)
            self.assertTrue(all("Range" in headers for _, headers in start.requests))
            self.install(url, allow, "--allow-origin", other.url, "--strict-ci")
            self.assertEqual(len(other.requests), 2)
            self.assertTrue(all("Range" in headers for _, headers in other.requests))
            start.location = "/asset"
            self.install(url, allow, "--jobs=1")
            start.location = other.url.replace("https:", "") + "/asset"
            self.assertIn("redirect rejected", self.install(url, allow, "--jobs=1", ok=False))
            self.assertEqual(len(other.requests), 2)
            for target in ("/start", start.url.replace("https:", "http:") + "/asset",
                           start.url.replace("://", "://SECRET@") + "/asset"):
                start.location = target
                self.install(url, allow, "--jobs=1", ok=False)

    def test_release_pin_precedes_all_transfers(self):
        from immutable import ELIDE, PY_SHA, URL, ZIP_DESC, ZIP_ROW
        from native_descriptor import signing_key

        with TemporaryDirectory(dir=self.root) as tmp, serve(self.root, payload=self.payload) as origin:
            work = Path(tmp)
            desc, app, prepared = work / "input", work / "app.exe", work / "prepared"
            # A second, compatible format would normally trigger a speed probe.
            extra = ZIP_ROW.replace(" zip ", " tgz ").replace(".zip", ".tgz")
            text = (ZIP_DESC + extra).replace(URL, origin.url).replace(PY_SHA, "0" * 64)
            desc.write_text(text)
            with signing_key(work) as (key, sign):
                run(self.builder, "--prepare", key, desc, prepared)
                run(self.builder, "--seal", key, prepared, sign(prepared), app)
            for tag in ("1.7.0-rc.1", "v1.7.0-rc.1"):
                result = subprocess.run(
                    ["sh", app, "--events=jsonl-v2", "--with-python", "--release-bundle", ELIDE,
                     "--expect-release=elide-dev/elide@" + tag, "--prefix", work / "out"],
                    env=dict(PATH=os.environ["PATH"], HOME=tmp), cwd=work, timeout=15,
                    capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                events = [json.loads(line) for line in result.stdout.splitlines()]
                self.assertEqual(events[-1]["release_verification"], "rejected")
                self.assertFalse(any(e["event"] == "selection" for e in events))
                self.assertFalse((work / "out").exists() or origin.requests)

    def test_strict_ci_before_transfer(self):
        class Origin(Handler):
            def do_POST(self):
                self.server.posts.append(self.path)
                self.send_error(403)

        with (TemporaryDirectory(dir=self.root) as tmp,
              serve(self.root, handler=Origin, payload=self.payload, posts=[]) as base,
              serve(self.root, payload=self.payload) as other,
              serve(self.root, None, origin=base.server_port) as proxy):
            work = Path(tmp)
            desc, app, dest = work / "input", work / "app.exe", work / "dest"
            row = f"{OS} {ARCH} base default zip {len(self.payload)} {hashlib.sha256(self.payload).hexdigest()}"
            desc.write_text(
                "Example 1 39\nlauncher tool\ninteractive on\nquestion confirm Install?\n"
                f"telemetry opt-out {base.url}/v1/logs\n"
                f"{row} {base.url}/base.zip\n"
                "github https://api.github.com/repos/org/repo/releases/assets/123\n"
                f"{row.replace(' zip ', ' tgz ')} {base.url}/base.tgz\n"
                f"component python {row} {other.url}/overlay.zip\n")
            run(self.builder, desc, app)
            env = dict(PATH=os.environ["PATH"], HOME=tmp, TMPDIR=tmp, GITHUB_TOKEN="SECRET",
                       HTTPS_PROXY=proxy.url, INSTALLER_TELEMETRY="1", RHUN_TELEMETRY="1")

            def invoke(*args, ok=False):
                result = subprocess.run(["sh", app, "--prefix", dest, *args], env=env, cwd=work,
                                        stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=15)
                self.assertNotIn("SECRET", result.stdout + result.stderr)
                self.assertEqual(result.returncode == 0, ok, result.stderr)
                return result

            allow = "--allow-origin=" + base.url
            for invalid in ("http://localhost", "https://user:SECRET@localhost", "https://*.example.org",
                            base.url + "/path", base.url + "?query", base.url + "#fragment"):
                invoke("--allow-origin", invalid)
            for flag in ("--add-path", "--register", "--shell=sh", "--telemetry", "--interactive",
                         "--allow-native", "--preserve-installer", "--proxy=" + proxy.url):
                self.assertIn("--strict-ci", invoke(flag, "--strict-ci").stderr)
            for flags in (("--allow-origin", other.url), (allow, "--with-python"),
                          (allow, "--github", "--installer-format=zip")):
                self.assertIn("origin is not allowed", invoke(*flags).stderr)
            self.assertFalse(base.requests or other.requests or base.posts or proxy.requests)
            self.assertFalse(dest.exists())
            plan = json.loads(invoke("--plan", "--json", "--strict-ci", allow, ok=True).stdout)
            self.assertFalse(plan["add_path"] or plan["register"] or plan["telemetry"]["success"])
            self.assertEqual(plan["telemetry"]["failure"], "off")
            self.assertIn("Direct", plan["transport"])
            invoke("--strict-ci", "--installer-format=zip", allow, "--jobs=1", ok=True)
            self.assertEqual((dest / "bin/tool").read_bytes(), self.file)
            self.assertFalse((work / ".profile").exists() or (work / ".local").exists())
            self.assertEqual(len(base.requests), 1)
            self.assertFalse(base.posts or other.requests or proxy.requests)

    def test_origin(self):
        with serve(self.root, payload=self.payload) as origin:
            self.install(origin.url)
            self.assertEqual([v for v, _ in origin.requests], ["TLSv1.3"] * 2)
            self.assertTrue(all("Range" in h for _, h in origin.requests))
            wrong_host = self.install(origin.url.replace("localhost", "127.0.0.1"), ok=False)
            self.assertIn("certificate or hostname verification failed", wrong_host)
            untrusted = self.install(origin.url, builder=BUILDER, ok=False,
                                     SSL_CERT_FILE=str(self.root / "ca.pem"))
            self.assertIn("certificate or hostname verification failed", untrusted)
            with serve(self.root, None, payload=self.payload) as plain:
                origin.location = plain.url
                self.install(origin.url + "/redirect", ok=False)
                self.assertFalse(plain.requests)
            origin.location = origin.url.replace("://", "://SECRET@")
            self.install(origin.url + "/redirect", ok=False)
            origin.location = origin.url
            self.install(origin.url + "/redirect")
        with serve(self.root, ssl.TLSVersion.TLSv1_2, payload=self.payload) as old:
            self.assertIn("TLS 1.3 required", self.install(old.url, ok=False))
            self.assertFalse(old.requests)

    def test_proxies(self):
        with serve(self.root, payload=self.payload) as origin, \
                serve(self.root, None, origin=origin.server_port) as proxy:
            plan = self.install(origin.url, "--plan", "--proxy", proxy.url)
            self.assertIn("Explicit HTTP CONNECT", plan)
            self.assertNotIn(proxy.url, plan)
            self.install(origin.url, "--proxy", proxy.url, NO_PROXY="*")
            self.install(origin.url, https_proxy=proxy.url)
            self.install(origin.url, ALL_PROXY=proxy.url)
            self.assertEqual(len(proxy.requests), 6)
            self.install(origin.url, "--no-proxy", HTTPS_PROXY=proxy.url)
            self.install(origin.url, HTTPS_PROXY=proxy.url, NO_PROXY="localhost")
            auth = proxy.url.replace("://", "://user:SECRET@")
            self.install(origin.url, "--plan", HTTPS_PROXY=auth)
            denied = self.install(origin.url, HTTPS_PROXY=auth, ok=False)
            self.assertIn("proxy credentials require an HTTPS proxy", denied)
            self.assertEqual(len(proxy.requests), 6)
            self.install(origin.url, "--proxy", proxy.url, "--no-proxy", ok=False)
            for bad in ["http://user:SECRET@localhost:80", "socks5://localhost",
                        "http://", "http://localhost:0", "http://localhost:65536",
                        "https://localhost/path"]:
                self.install(origin.url, "--plan", "--proxy", bad, ok=False)
            self.assertEqual(len(origin.requests), 10)
            with serve(self.root, origin=origin.server_port) as secure:
                auth = secure.url.replace("://", "://user:SECRET@")
                self.install(origin.url, HTTPS_PROXY=auth)
                self.assertEqual(len(secure.requests), 2)
                self.assertTrue(all("Proxy-Authorization" in h for _, h in secure.requests))
                self.assertTrue(all("Proxy-Authorization" not in h for _, h in origin.requests))
                self.install(origin.url, "--proxy", secure.url.replace("localhost", "127.0.0.1"),
                             ok=False)
            with serve(self.root, ssl.TLSVersion.TLSv1_2, origin=origin.server_port) as old:
                rejected = self.install(origin.url, "--proxy", old.url, ok=False)
                self.assertIn("TLS 1.3 required", rejected)
                self.assertFalse(old.requests)

    def test_range_retry(self):
        with serve(self.root, payload=self.payload) as origin, \
                serve(self.root, None, origin=origin.server_port) as proxy:
            rows = self.install(origin.url + "/bad-range", "--proxy", proxy.url, "--events=jsonl-v2", "--github")
            # This descriptor has no GitHub alternative.
            self.assertEqual(rows[0]["source"], "cdn")
            transfer, = [e for e in rows if "transfer_mode" in e]
            self.assertEqual((transfer["event"], transfer["phase"], transfer["transfer_mode"]),
                             ("complete", "download", "full"))
            self.assertEqual((transfer["range_count"], transfer["retries"]), (2, 1))
            self.assertIsNone(transfer["transport_error"])
            # A failed range may cancel its sibling before the GET or CONNECT.
            self.assertIn(len(proxy.requests), (2, 3))
            self.assertIn(["Range" in h for _, h in origin.requests], ([True, False], [True, True, False]))
            self.assertTrue(all(version == "TLSv1.3" for version, _ in origin.requests))

    def test_transport_events(self):
        with serve(self.root, payload=self.payload) as origin:
            rows = self.install(origin.url, "--events=jsonl-v2")
            transfer, = [e for e in rows if "transfer_mode" in e]
            self.assertEqual((transfer["transfer_mode"], transfer["range_count"], transfer["retries"]),
                             ("ranges", 2, 0))
            failed = self.install(origin.url, "--events=jsonl-v2", builder=BUILDER, ok=False)
            failure, = [e for e in failed if e["event"] == "failure" and e["phase"] == "download"]
            self.assertEqual((failure["transfer_mode"], failure["range_count"], failure["retries"]),
                             ("full", 2, 1))
            self.assertEqual(failure["transport_error"], "tls")
            self.assertEqual(failed[-1]["error"], "download")

    def test_duplicate_range_does_not_hide_conflict(self):
        with serve(self.root, payload=self.payload) as origin:
            self.install(origin.url + "/duplicate-range")
            self.assertIn(["Range" in h for _, h in origin.requests], ([True, False], [True, True, False]))

    def test_cancel_parallel_download(self):
        with TemporaryDirectory(dir=self.root) as tmp, \
                serve(self.root, ready=threading.Event(), release=threading.Event()) as origin:
            root = Path(tmp)
            release, setup = root / "input", root / "setup.exe"
            release.write_text(f"Example 1 39\n{OS} {ARCH} base default zip "
                               f"{len(self.payload)} {hashlib.sha256(self.payload).hexdigest()} "
                               f"{origin.url}/stall\n")
            run(self.builder, release, setup)
            process = subprocess.Popen(
                ["sh", setup, "--jobs", "2", "--no-proxy", "--events=jsonl-v2"], start_new_session=True,
                env=dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin"), text=True,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                self.assertTrue(origin.ready.wait(10))
                os.killpg(process.pid, signal.SIGINT)
                out, error = process.communicate(timeout=6)
                self.assertIn("Cancelled.", error)
                rows = [json.loads(line) for line in out.splitlines()]
                self.assertEqual(sum(e["event"] == "result" for e in rows), 1)
                self.assertEqual((rows[-1]["event"], rows[-1]["error"]), ("result", "cancelled"))
                transfer, = [e for e in rows if "transfer_mode" in e]
                self.assertEqual((transfer["event"], transfer["transfer_mode"], transfer["range_count"],
                                  transfer["retries"], transfer["transport_error"]),
                                 ("failure", "ranges", 2, 0, None))
                self.assertNotEqual(process.returncode, 0)
                self.assertEqual(len(origin.requests), 2)
                self.assertTrue(all("Range" in h for _, h in origin.requests))
                self.assertEqual(set(root.iterdir()), {release, setup})
            finally:
                origin.release.set()
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()

    def test_component_pins(self):
        import tarfile
        from native_descriptor import signing_key

        # The gzip overlay wins on slow links. Its ZIP alternative would
        # normally win with more workers on a fast link.
        content = hashlib.shake_256(b"component").digest(8192) * 2
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w:gz", format=tarfile.USTAR_FORMAT) as bundle:
            info = tarfile.TarInfo("python")
            info.size = len(content)
            bundle.addfile(info, io.BytesIO(content))
        other = io.BytesIO()
        with zipfile.ZipFile(other, "w") as bundle:
            bundle.writestr("python", content)
        with (TemporaryDirectory(dir=self.root) as tmp,
              serve(self.root, payload=self.payload) as base,
              serve(self.root, payload=tar.getvalue()) as overlay,
              serve(self.root, payload=other.getvalue()) as alternate):
            root = Path(tmp)
            app, desc, prepared = root / "app.exe", root / "input", root / "prepared"

            def row(server, name, component=""):
                data = server.payload
                return (f"{component}{OS} {ARCH} base default {name} {len(data)} "
                        f"{hashlib.sha256(data).hexdigest()} {server.url}/app.{name}\n")

            desc.write_text("Example 1 39\nmanifest .owned\n" + row(base, "zip") +
                            row(overlay, "tgz", "component python ") +
                            row(alternate, "zip", "component python ") +
                            row(alternate, "zip", "component tools "))
            with signing_key(root) as (key, sign):
                run(self.builder, "--prepare", key, desc, prepared)
                run(self.builder, "--seal", key, prepared, sign(prepared), app)
            args = ["--plan", "--json", "--no-banner", "--with-python"]
            plan = json.loads(run(app, *args, "--jobs=1", "--mbps=1"))
            self.assertEqual((plan["format"], plan["components"][0]["format"]), ("zip", "tgz"))
            fast = ["--jobs=8", "--mbps=100000", "--github"]
            self.assertEqual(json.loads(run(app, *args, *fast))["components"][0]["format"], "zip")
            base_pin = "--install-digest=sha256:" + plan["sha256"]
            pin = "python:sha256:" + plan["components"][0]["sha256"]
            part = "--component-digest=" + pin
            locked = [part, "--with-python", base_pin]
            approved = json.loads(run(app, *args, *fast, base_pin, "--component-digest", pin))
            self.assertEqual(approved["components"], plan["components"])

            env = dict(os.environ, RUNNER_TOOL_CACHE=tmp)
            cache = root / "rhun-archives-v1"

            def attempt(name, flags, ok):
                dest = root / name
                p = subprocess.run(["sh", app, "--no-proxy", "--prefix", dest, "--events=jsonl",
                                    *flags], text=True, capture_output=True, env=env, timeout=25)
                self.assertEqual(ok, not p.returncode, p.stderr)
                self.assertEqual(dest.exists(), ok)
                if ok:
                    self.assertEqual((dest / "bin/tool").read_bytes(), self.file)
                    self.assertEqual((dest / "python").read_bytes(), content)
                return [json.loads(line) for line in p.stdout.splitlines()]

            for flags in ([part, "--with-python"], [base_pin, "--with-python"], [part, base_pin],
                          [*locked, "--with-tools"], [*locked, part], [*locked, part.replace("sha256:", "blake3:")],
                          [base_pin, "--with-python", part.replace("python:", "unknown:")],
                          [base_pin, "--with-python", part.replace("sha256:", "blake3:")],
                          [base_pin, "--with-python", "--component-digest=python:sha256:" + "0" * 64]):
                events = attempt("bad", [*flags, "--tool-cache"], False)
                self.assertEqual([e["event"] for e in events], ["result"])
                self.assertFalse(cache.exists())
            self.assertFalse(base.requests or overlay.requests or alternate.requests)

            attempt("online", [*fast, *locked, "--tool-cache"], True)
            hits = attempt("cached", [*locked, "--tool-cache", "--jobs=1"], True)
            self.assertFalse(any(e["phase"] == "download" for e in hits))
            # Repair a missing overlay without repeating --with-python.
            (root / "online/python").unlink()
            attempt("online", [part, base_pin, "--tool-cache"], True)
            entry = cache / plan["components"][0]["sha256"]
            entry.write_bytes(b"x" * entry.stat().st_size)
            events = attempt("corrupt", [*locked, "--tool-cache"], False)
            self.assertEqual(events[-1]["error"], "verify")
            self.assertFalse(any(e["phase"] == "extract" and e["component"] == "python" for e in events))

            base_file, extra = root / "local.zip", root / "python.tgz"
            base_file.write_bytes(self.payload)
            extra.write_bytes(overlay.payload)
            local = [base_pin, "--archive", base_file, f"--with-python={extra}", part]
            attempt("offline", local, True)
            extra.write_bytes(b"x" * extra.stat().st_size)
            self.assertEqual(attempt("tampered", local, False)[-1]["error"], "verify")
            self.assertEqual([len(s.requests) for s in (base, overlay, alternate)], [1, 1, 0])


if __name__ == "__main__":
    unittest.main()
