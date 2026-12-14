"""Exercise the real archive pipeline over TLS with a disposable root CA."""
import hashlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
from tempfile import TemporaryDirectory
import threading
import time
import unittest
import zipfile

from test import ARCH, OS, BUILDER, run
from transport import Handler, certificates, fixture_builder, serve


def archive(name, conflict=False):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w") as z:
        z.writestr("version/child" if conflict else "version", name)
        z.writestr(f"lib/{name}", b"a" * (512 << 10))
    return out.getvalue()


class Origin(Handler):
    def do_GET(self):
        server = self.server
        name = self.path.split("?", 1)[0].strip("/")
        with server.lock:
            server.requests.append((name, self.headers.get("Range")))
            if len(server.requests) == server.goal:
                server.ready.set()
        # First requests must all get as far as the origin before any can
        # finish. A stalled request stays open until the test releases it.
        if not server.ready.wait(15):
            return
        if server.stall_range and self.headers.get("Range", "").startswith("bytes=0-"):
            server.release.wait(15)
            return
        if name in server.hold and not server.release.wait(15):
            return
        if name == server.reject:
            self.send_error(404)
            return
        data = server.archives[name]
        if name == server.corrupt:
            data = b"!" + data[1:]
        if "Range" in self.headers:
            lo, hi = map(int, self.headers["Range"].removeprefix("bytes=").split("-"))
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {lo}-{hi}/{len(data)}")
            data = data[lo:hi + 1]
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except OSError:
            pass  # The installer cancels stalled connections on failure.


@unittest.skipIf(os.name == "nt", "Requires the POSIX fixture toolchain")
class Pipeline(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = TemporaryDirectory(dir=BUILDER.parent)
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        certificates(cls.root)
        cls.builder = fixture_builder(cls.root)

    def check_events(self, text, error):
        self.assertNotIn("SECRET", text)
        records = [json.loads(line) for line in text.splitlines()]
        self.assertEqual(sum(r["event"] == "result" for r in records), 1)
        last = records.pop()
        self.assertEqual((last["event"], last["error"], last["ok"]), ("result", error, error is None))
        active, seen, order = {}, set(), []
        for row in records:
            op, phase = row["op_id"], (row["phase"], row["component"])
            self.assertEqual(row["v"], 1)
            if row["event"] == "start":
                self.assertNotIn(op, seen)
                seen.add(op)
                active[op] = row
            else:
                before = active[op]
                self.assertEqual((before["phase"], before["component"]), phase)
                self.assertGreaterEqual(row["bytes"], before["bytes"])
                self.assertGreaterEqual(row["elapsed_ms"], before["elapsed_ms"])
                if row["event"] == "progress":
                    active[op] = row
                    continue
                self.assertIn(row["event"], ("complete", "failure"))
                del active[op]
            order.append((row["event"], *phase))
        self.assertFalse(active)
        return order

    def install(self, jobs=2, names=("base", "python"), *, error=None, hold=(),
                corrupt=None, reject=None, delay=False, actions=False, stall_range=False):
        archives = {n: archive(n, error == "overlay" and n == "python") for n in names}
        with TemporaryDirectory(dir=self.root) as tmp, serve(
                self.root, RequestHandlerClass=Origin, archives=archives, hold=hold,
                corrupt=corrupt, reject=reject, goal=jobs, ready=threading.Event(),
                release=threading.Event(), lock=threading.Lock(), stall_range=stall_range) as server:
            root = Path(tmp)
            setup, desc = root / "setup.exe", root / "release"
            dest = root / "install"
            dest.mkdir(mode=0o700)
            (dest / "version").write_text("previous")
            (dest / ".owned").write_text("version\n")
            (dest / ".owned").chmod(0o600)
            rows = ["Example 1 39\nmanifest .owned\n"]
            for name, data in archives.items():
                tag = "" if name == "base" else f"component {name} "
                rows.append(f"{tag}{OS} {ARCH} base default zip {len(data)} "
                            f"{hashlib.sha256(data).hexdigest()} {server.url}/{name}?sig=SECRET\n")
            desc.write_text("".join(rows))
            run(self.builder, desc, setup)
            output = root / "events.jsonl"
            output_mode = ["--github-actions", "--no-summary"] if actions else ["--events=jsonl"]
            args = ["sh", setup, "--no-proxy", "--no-telemetry", *output_mode,
                    "--jobs", str(jobs), "--prefix", dest, *[f"--with-{n}" for n in names[1:]]]
            with output.open("w") as out:
                proc = subprocess.Popen(args, start_new_session=True, stdout=out, stderr=subprocess.PIPE,
                                        env=dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin", SECRET="SECRET"))
                try:
                    self.assertTrue(server.ready.wait(8), server.requests)
                    if error == "cancelled":
                        os.killpg(proc.pid, signal.SIGTERM)
                    if delay:
                        # Release the blocked component only once the base has
                        # actually extracted. No assumption about worker speed.
                        deadline = time.monotonic() + 8
                        while not (list(root.glob("install.install-*/tree/version")) and
                                   not list(root.glob("install.install-*/payload"))):
                            self.assertLess(time.monotonic(), deadline, output.read_text())
                            time.sleep(0.01)
                        self.assertEqual((dest / "version").read_text(), "previous")
                        self.assertEqual(len(server.requests), jobs)
                        server.release.set()
                    _, stderr = proc.communicate(timeout=8)
                finally:
                    server.release.set()
                    if proc.poll() is None:
                        os.killpg(proc.pid, signal.SIGKILL)
                        proc.wait()
            self.assertEqual(proc.returncode == 0, error is None, stderr)
            self.assertEqual(set(root.iterdir()), {desc, setup, output, dest})
            if actions:
                self.assertFalse(stderr)
                self.assertEqual((dest / "version").read_text(), names[-1])
                return output.read_text(), server.requests
            order = self.check_events(output.read_text(), error)
            if error:
                self.assertEqual((dest / "version").read_text(), "previous")
                self.assertEqual(set(dest.iterdir()), {dest / ".owned", dest / "version"})
                self.assertNotIn(("start", "install", ""), order)
            else:
                self.assertEqual((dest / "version").read_text(), names[-1])
                self.assertEqual([n for e, p, n in order if (e, p) == ("start", "overlay")], list(names[1:]))
                for name in names:
                    self.assertTrue((dest / "lib" / name).is_file())
                    self.assertLess(order.index(("complete", "verify", name)),
                                    order.index(("start", "extract", name)))
            return order, server.requests

    def test_serial(self):
        order, _ = self.install(jobs=1)
        self.assertLess(order.index(("complete", "extract", "base")),
                        order.index(("start", "download", "python")))

    def test_extract_while_component_downloads(self):
        order, _ = self.install(hold=("python",), delay=True)
        self.assertLess(order.index(("start", "download", "python")),
                        order.index(("complete", "download", "base")))
        self.assertLess(order.index(("complete", "extract", "base")),
                        order.index(("complete", "download", "python")))

    def test_overlapping_actions_groups(self):
        output, _ = self.install(hold=("python",), delay=True, actions=True)
        self.assertNotIn("SECRET", output)
        self.assertEqual([line for line in output.splitlines() if line.startswith("::")], [
            "::group::📦 Download", "::endgroup::",
            "::group::🔏 Verify", "::endgroup::",
            "::group::⚡ Install", "::endgroup::",
        ])
        downloads = output.split("::endgroup::", 1)[0]
        for name in ("base", "python"):
            self.assertEqual(downloads.count(f"download {name} "), 1)

    def test_ranges_share_worker_budget_and_overlays_reuse_slots(self):
        names = ("base", "python", "extra", "three", "four", "five")
        _, requests = self.install(jobs=5, names=names, hold=names[1:], delay=True)
        self.assertEqual(sum(bool(r) for n, r in requests if n == "base"), 2)
        self.assertCountEqual([n for n, _ in requests if n != "base"], names[1:])

    def test_failed_transfer_or_bad_digest_aborts_stalled_peer(self):
        for bad, stalled in (("base", "python"), ("python", "base")):
            for kind, key in (("verify", "corrupt"), ("download", "reject")):
                with self.subTest(bad=bad, error=kind):
                    order, _ = self.install(error=kind, hold=(stalled,), **{key: bad})
                    self.assertIn(("failure", kind, bad), order)
                    self.assertNotIn(("start", "extract", bad), order)

    def test_overlay_conflict(self):
        order, _ = self.install(error="overlay")
        self.assertIn(("failure", "overlay", "python"), order)

    def test_failed_range_aborts_stalled_sibling_before_full_retry(self):
        # One range gets 404, the second range and the component don't reply.
        # The full retry must still reach the server and terminate promptly.
        _, requests = self.install(jobs=3, reject="base", stall_range=True,
                                   hold=("python",), error="download")
        self.assertEqual([bool(r) for n, r in requests if n == "base"], [True, True, False])

    def test_cancel(self):
        order, _ = self.install(error="cancelled", hold=("base", "python"))
        for name in ("base", "python"):
            self.assertIn(("failure", "download", name), order)


if __name__ == "__main__":
    unittest.main()
