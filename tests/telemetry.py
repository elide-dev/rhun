"""Exercise consent and the real HTTPS exporter with only local TLS endpoints."""
import hashlib
import io
import json
import os
from pathlib import Path
import ssl
import subprocess
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest.mock import patch
import zipfile

from test import ARCH, BUILDER, OS, run
import transport
from ui import terminal

TOKEN = "phc_Example123"
PROMPT = "Share error?"


class Collector(transport.Handler):
    def do_POST(self):
        data = self.rfile.read(int(self.headers["Content-Length"]))
        self.server.posts.append((self.connection.version(), self.path, self.headers, data))
        if self.server.stall:
            self.server.stall.wait(20)
            return
        self.send_response(self.server.code)
        if self.server.code == 307:
            self.send_header("Location", self.server.location)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")


class Reporting(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = TemporaryDirectory(dir=BUILDER.parent)
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        transport.certificates(cls.root)
        cls.builder = transport.fixture_builder(cls.root)
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("bin/PRIVATE-FILE", "PRIVATE-DATA")
        cls.payload = buf.getvalue()
        cls.archive = cls.root / "PRIVATE-ARCHIVE.zip"
        cls.archive.write_bytes(cls.payload)

    def receiver(self, tls=ssl.TLSVersion.TLSv1_3):
        with patch.object(transport, "Handler", Collector):
            return self.enterContext(transport.serve(
                self.root, tls, posts=[], payload=b"", code=200, stall=None))

    def setUp(self):
        self.exe = self.root / "setup.exe"
        self.origin = self.enterContext(transport.serve(self.root, payload=self.payload))
        self.collector = self.receiver()
        self.endpoint = self.collector.url + "/v1/logs"

    def tearDown(self):
        # Every expected POST must have been consumed explicitly by check_post().
        self.assertFalse(self.collector.posts)
        self.assertFalse(self.collector.requests)
        self.assertTrue(all("Authorization" not in h for _, h in self.origin.requests))

    def build(self, mode="opt-in", *, token=TOKEN, endpoint=None, questions=True,
              directive=None, ok=True):
        self.exe.unlink(missing_ok=True)
        descriptor = self.root / "release"
        config = "Example 2.1 39\n"
        if questions:
            config += f"interactive on\nquestion confirm Install?\nquestion report {PROMPT}\n"
        if directive is not None:
            config += directive + "\n"
        elif mode:
            config += f"telemetry {mode} {endpoint or self.endpoint}"
            config += f" {token}\n" if token else "\n"
        config += (f"{OS} {ARCH} base default zip {len(self.payload)} "
                   f"{hashlib.sha256(self.payload).hexdigest()} {self.origin.url}/PRIVATE-URL\n")
        descriptor.write_text(config)
        output = run(self.builder, descriptor, self.exe, ok=ok)
        self.assertNotIn(TOKEN, output)
        self.assertEqual(self.exe.exists(), ok)

    def stage(self, *args, ok=True, inspect=False, answers=None, **environment):
        with TemporaryDirectory(dir=self.root, prefix="PRIVATE-HOME-") as tmp:
            dest = Path(tmp) / "PRIVATE-DEST"
            flags = ["--jobs", "1", "--prefix", str(dest), *args]
            env = dict(PATH=os.environ["PATH"], HOME=tmp, TMPDIR=tmp, USER="PRIVATE-USER",
                       HOSTNAME="PRIVATE-HOST", **environment)
            if answers is None:
                result = subprocess.run(["sh", self.exe, *flags], capture_output=True, env=env,
                                        text=True, timeout=12)
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode == 0, ok, output)
            else:
                output = terminal(self.exe, flags, env, answers=answers, ok=ok).decode()
            self.assertNotIn(TOKEN, output)
            if ok and not inspect:
                self.assertEqual((dest / "bin/PRIVATE-FILE").read_text(), "PRIVATE-DATA")
            else:
                self.assertFalse(dest.exists())
            return output

    @staticmethod
    def attributes(entries):
        values = {}
        for item in entries:
            assert set(item) == {"key", "value"}
            name = item["key"]
            assert name not in values
            values[name] = item["value"]
        return values

    def check_post(self, error=None, *, token=TOKEN, event="install"):
        self.assertEqual(len(self.collector.posts), 1)
        tls, path, headers, data = self.collector.posts.pop()
        self.assertEqual(tls, "TLSv1.3")
        self.assertEqual(path, "/v1/logs")
        self.assertEqual(headers.get_content_type(), "application/json")
        self.assertEqual(headers.get("Authorization"), f"Bearer {token}" if token else None)
        for field in ("Cookie", "Referer", "Proxy-Authorization", "X-Forwarded-For"):
            self.assertNotIn(field, headers)
        for private in (TOKEN, "PRIVATE-", "https://", str(self.root), self.origin.url,
                        hashlib.sha256(self.payload).hexdigest(), "traceId", "spanId"):
            self.assertNotIn(private.encode(), data)
        packet = json.loads(data)
        self.assertEqual(set(packet), {"resourceLogs"})
        resource, = packet["resourceLogs"]
        self.assertEqual(set(resource), {"resource", "scopeLogs"})
        self.assertEqual(set(resource["resource"]), {"attributes"})
        meta = self.attributes(resource["resource"]["attributes"])
        self.assertEqual(meta.pop("service.name"), {"stringValue": "Example"})
        self.assertEqual(meta.pop("service.version"), {"stringValue": "2.1"})
        self.assertEqual(meta.pop("os.type"), {"stringValue": OS})
        version = meta.pop("os.version")
        self.assertEqual(set(version), {"stringValue"})
        self.assertRegex(version["stringValue"], r"^\d{1,4}\.\d{1,4}$")
        self.assertEqual(meta, {})

        scope, = resource["scopeLogs"]
        self.assertEqual(set(scope), {"scope", "logRecords"})
        self.assertEqual(scope["scope"], {"name": "installer"})
        log, = scope["logRecords"]
        self.assertEqual(set(log), {"severityNumber", "severityText", "body", "attributes",
                                    "timeUnixNano"})
        self.assertRegex(log["timeUnixNano"], r"^\d+$")
        self.assertEqual(int(log["timeUnixNano"]) % 60_000_000_000, 0)
        self.assertEqual(log["severityText"], "ERROR" if error else "INFO")
        self.assertEqual(log["severityNumber"], 17 if error else 9)
        self.assertEqual(log["body"], {"stringValue": event + (".failure" if error else ".success")})
        metrics = self.attributes(log["attributes"])
        self.assertEqual(metrics.pop(event + ".success"), {"boolValue": not error})
        if error:
            self.assertEqual(metrics.pop("error.type"), {"stringValue": error})
        for key in ("download.duration_ms", event + ".duration_ms"):
            value = metrics.pop(key)
            self.assertEqual(set(value), {"intValue"})
            self.assertRegex(value["intValue"], r"^\d+$")
            self.assertEqual(int(value["intValue"]) % 100, 0)
            self.assertLessEqual(int(value["intValue"]), 3_600_000)
        self.assertEqual(metrics, {})

    @unittest.skipUnless(OS == "macos", "native publisher verification needs macOS")
    def test_native_failure(self):
        from native_descriptor import signing_key

        with TemporaryDirectory(dir=self.root) as work:
            root = Path(work)
            source, desc, app = (root / n for n in ("input", "elide.run", "app.exe"))
            # A signed stage with the correct file digest but no Apple signature.
            source.write_text(
                f"Example 2.1 39\ntelemetry opt-in {self.endpoint} {TOKEN}\n"
                f"macos {ARCH} base default pkg {len(self.payload)} "
                f"{hashlib.sha256(self.payload).hexdigest()} {self.origin.url}/PRIVATE-URL\n"
                "publisher team AB12CD34EF\n")
            with signing_key(root) as (key, sign):
                run(self.builder, "--prepare", key, source, desc)
                run(self.builder, "--seal", key, desc, sign(desc), app)
            for action in ("--verify-only", "--allow-native"):
                result = subprocess.run(["sh", app, action, "--telemetry", "--archive", self.archive],
                                        env=dict(PATH=os.environ["PATH"], HOME=work, TMPDIR=work),
                                        timeout=20, capture_output=True)
                self.assertEqual(result.returncode, 1, result)
                self.assertIn(b"native publisher verification failed", result.stderr)
                self.assertFalse(list(root.glob("install-*")))
                if action == "--verify-only":
                    self.assertFalse(self.collector.posts)
                else:
                    self.assertNotIn(b"AB12CD34EF", self.collector.posts[0][-1])
                    self.check_post("verify", event="handoff")

    def test_not_configured(self):
        self.build(mode=None, questions=False)
        self.stage()
        self.stage("--no-telemetry")
        self.stage("--telemetry", ok=False)
        self.assertEqual(len(self.origin.requests), 2)

    def test_opt_in(self):
        self.build()
        self.stage()
        self.assertFalse(self.collector.posts)
        self.stage("--telemetry")
        self.check_post()
        self.stage(INSTALLER_TELEMETRY="1")
        self.check_post()

    def test_opt_out(self):
        self.build("opt-out")
        self.stage()
        self.check_post()
        self.stage("--no-telemetry")
        self.stage("--telemetry", DO_NOT_TRACK="1")
        self.stage("--telemetry", OTEL_SDK_DISABLED="true")
        self.stage("--telemetry", INSTALLER_TELEMETRY="invalid")
        self.stage("--telemetry", RHUN_TELEMETRY="off")
        self.stage("--telemetry", INSTALLER_TELEMETRY="0")
        self.stage("--no-telemetry", INSTALLER_TELEMETRY="1")
        self.stage("--no-telemetry", "--telemetry")
        self.stage("--telemetry", "--no-telemetry")
        self.stage(DO_NOT_TRACK="1")
        self.stage(INSTALLER_TELEMETRY="0")

    def test_inspection_never_reports(self):
        self.build("opt-out")
        for flag in ("--plan", "--dry-run", "--help", "--version", "--list", "--preview",
                     "--list-files", "--verify-only"):
            with self.subTest(flag=flag):
                self.stage(flag, "--telemetry", inspect=True)
                self.assertFalse(self.collector.posts)
        self.assertEqual(len(self.origin.requests), 2)
        self.origin.payload = b"wrong size"
        self.stage("--verify-only", "--telemetry", inspect=True, ok=False)

    def test_local_archive(self):
        self.build("opt-out")
        self.stage("--archive", self.archive)
        self.assertFalse(self.collector.posts)
        self.stage("--archive", self.archive, "--telemetry")
        self.check_post()
        self.stage("--archive", self.archive, INSTALLER_TELEMETRY="1")
        self.check_post()
        self.assertFalse(self.origin.requests)

    def test_verify_failure(self):
        self.build("opt-out")
        self.origin.payload = self.payload[:-1] + bytes([self.payload[-1] ^ 1])
        self.assertIn("SHA-256 mismatch", self.stage(ok=False))
        self.check_post("verify")
        self.assertNotIn(PROMPT, self.stage("--archive", self.root / "missing", ok=False,
                                            answers=b"n\n"))

    def test_machine_output_preserves_terminal_consent(self):
        self.build("opt-out")
        self.origin.payload = b"short"
        for flag in ("--events=jsonl", "--github-actions"):
            with self.subTest(flag=flag):
                self.assertNotIn(PROMPT, self.stage(flag, answers=b"", ok=False))
                self.assertFalse(self.collector.posts)
                self.stage(flag, "--telemetry", answers=b"", ok=False)
                self.check_post("download")

    def test_download_failure(self):
        self.origin.payload = b"short"
        self.build("opt-out")
        self.assertIn("download failed", self.stage(ok=False))
        self.check_post("download")
        self.stage("--no-telemetry", ok=False)
        self.build()
        self.stage(ok=False)

    def test_interactive_failure(self):
        self.origin.payload = b"short"
        for mode in ("opt-in", "opt-out"):
            with self.subTest(mode=mode):
                self.build(mode)
                for reply in (b"n\n", b"\n"):
                    self.assertIn(PROMPT, self.stage(ok=False, answers=reply))
                    self.assertFalse(self.collector.posts)
                accepted = self.stage(ok=False, answers=b"y\n")
                self.assertIn(PROMPT, accepted)
                self.assertIn(self.endpoint, accepted)
                self.assertIn("IP address", accepted)
                self.check_post("download")
                refused = self.stage("--telemetry", ok=False, answers=b"n\n")
                self.assertIn(PROMPT, refused)
                self.assertNotIn(PROMPT, self.stage("--no-telemetry", ok=False, answers=b"y\n"))
                self.assertNotIn(PROMPT, self.stage(ok=False, answers=b"y\n", DO_NOT_TRACK="1"))

    def test_prompt_gates(self):
        self.origin.payload = b"short"
        self.build()
        for env in (dict(CI="1"), dict(CODEX_THREAD_ID="test"), dict(NO_COLOR="1"),
                    dict(TERM="dumb")):
            self.assertNotIn(PROMPT, self.stage(ok=False, answers=b"n\n", **env))
        self.assertNotIn(PROMPT, self.stage("--plain", ok=False, answers=b"n\n"))
        self.assertNotIn(PROMPT, self.stage("--noninteractive", ok=False, answers=b"n\n"))
        self.build("opt-out")
        self.assertNotIn(PROMPT, self.stage(ok=False, answers=b"n\n", CI="1"))
        self.assertFalse(self.collector.posts)
        self.build(questions=False)
        self.assertNotIn(PROMPT, self.stage(ok=False, answers=b"n\n"))

    def test_guided_install(self):
        self.build("opt-out")
        self.stage("--interactive", inspect=True, answers=b"n\n")
        self.assertFalse(self.collector.posts)
        self.origin.payload = b"short"
        output = self.stage("--interactive", ok=False, answers=b"y\ny\n")
        self.assertIn(PROMPT, output)
        self.check_post("download")

    def test_proxy_authorization(self):
        self.build()
        with transport.serve(self.root, origin=self.collector.server_port) as proxy:
            url = proxy.url.replace("://", "://user:PRIVATE-SECRET@")
            self.stage("--archive", self.archive, "--telemetry", HTTPS_PROXY=url)
            self.check_post()
            self.assertEqual(len(proxy.requests), 1)
            self.assertIn("Proxy-Authorization", proxy.requests[0][1])
            self.assertNotIn("Authorization", proxy.requests[0][1])

    def test_keyless(self):
        self.build(token=None)
        self.stage("--telemetry")
        self.check_post(token=None)

    def test_transport_safety(self):
        destination = self.receiver()
        self.collector.code = 307
        self.collector.location = destination.url + "/v1/logs"
        self.build("opt-out")
        self.stage()
        self.check_post()
        self.assertFalse(destination.posts or destination.requests)
        old = self.receiver(ssl.TLSVersion.TLSv1_2)
        self.build("opt-out", endpoint=old.url + "/v1/logs")
        self.stage()
        self.assertFalse(old.posts)
        self.build("opt-out", endpoint=self.endpoint.replace("localhost", "127.0.0.1"))
        self.stage()

    def test_timeout_is_bounded(self):
        self.build("opt-out")
        self.collector.stall = threading.Event()
        self.addCleanup(self.collector.stall.set)
        start = time.monotonic()
        self.stage()
        self.assertLess(time.monotonic() - start, 10)
        self.check_post()

    def test_bad_config(self):
        valid = f"telemetry opt-in {self.endpoint} {TOKEN}"
        for row in (valid.replace("https:", "http:"), valid.replace("://", "://user:SECRET@"),
                    valid.replace("opt-in", "always"), valid.replace(TOKEN, "secret"),
                    valid.replace(TOKEN, "phc_"), valid.replace("/v1/logs", "/v1/logs?secret"),
                    valid.replace("/v1/logs", "/../v1/logs"), valid.replace("/v1/logs", "/logs"),
                    valid + " extra", valid + "\n" + valid):
            with self.subTest(row=row):
                self.build(directive=row, ok=False)


if __name__ == "__main__":
    unittest.main()
