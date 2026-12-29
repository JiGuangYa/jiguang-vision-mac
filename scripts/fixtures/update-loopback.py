"""Drive only an isolated application copy and an ephemeral loopback server."""

import base64
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from uuid import uuid4

SCRIPTS = Path(__file__).resolve().parent.parent
LENGTH = 4 * 1024 * 1024
CHUNK = bytes(range(256)) * 256


class Feed(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_headers(self, code, length, ranges=False, offset=0):
        self.send_response(code)
        if length is not None:
            self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        if ranges:
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", '"local-fixture"')
        if code == 206:
            self.send_header("Content-Range", f"bytes {offset}-{LENGTH-1}/{LENGTH}")
        if code == 416:
            self.send_header("Content-Range", f"bytes */{LENGTH}")
        self.end_headers()

    def do_GET(self):
        root = self.server.root
        prefix = "/" + self.server.token
        if (self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}"
                or self.path not in (prefix + "/update.json", prefix + "/fixture.zip")):
            self.send_headers(404, 0)
            return
        path = self.path[len(prefix):]
        mode = (root / "mode").read_text()
        byte_range = self.headers.get("Range", "")
        with (root / "events").open("a") as log:
            print(mode, path, byte_range or "full", file=log)
        if mode in ("unsafe-archive", "oversized", "short", "unsolicited", "overflow", "missing"):
            # Consecutive failures can share their message. Do not release
            # this response until AX has observed the new request in flight.
            deadline = time.monotonic() + 8
            while not (root / ("started-" + mode)).exists():
                if time.monotonic() >= deadline:
                    self.send_headers(408, 0)
                    return
                time.sleep(0.05)
        if path == "/update.json":
            manifest = {
                "version": "99.1.0", "build": 99001, "minimumSystemVersion": "13.0",
                "archive": "fixture.zip", "length": LENGTH,
                "signature": base64.b64encode(bytes(64)).decode(),
                "notes": "- 仅限回环测试\n- 无效签名必须被拒绝",
            }
            if mode == "late":
                time.sleep(2)
                manifest["version"] = "99.2.0"
            if mode == "unsafe-archive":
                manifest["archive"] = "../fixture.zip"
            data = json.dumps(manifest).encode()
            if mode == "malformed":
                data = b"{"
            elif mode == "oversized":
                data += b" " * (1024 * 1024)
            try:
                self.send_headers(200, None if mode == "oversized" else len(data))
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass  # The closed check or oversized stream was cancelled.
            return
        if mode in ("missing", "unsolicited", "overflow", "short"):
            try:
                if mode == "missing":
                    self.send_headers(404, len(CHUNK))
                    self.wfile.write(CHUNK)
                elif mode == "unsolicited":
                    self.send_headers(206, LENGTH, True)
                    self.wfile.write(CHUNK * (LENGTH // len(CHUNK)))
                elif mode == "overflow":
                    self.send_headers(200, None)
                    self.wfile.write(CHUNK * (LENGTH // len(CHUNK) + 1))
                else:
                    self.send_headers(200, len(CHUNK))
                    self.wfile.write(CHUNK)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if byte_range and byte_range != f"bytes={LENGTH // 4}-":
            self.send_headers(400, 0)
            return
        offset = int(byte_range[6:-1]) if byte_range and mode != "ignored" else 0
        if mode == "reject" and byte_range:
            self.send_headers(416, 0)
            return
        first = root / ("dropped-" + mode)
        drop = mode in ("lost", "reject", "ignored", "cancel-retry", "no-range", "keyboard") and not first.exists()
        if drop:
            first.touch()
        self.send_headers(206 if offset else 200, LENGTH - offset, mode != "no-range", offset)
        retrying = first.exists() and not drop
        try:
            for position in range(offset, LENGTH, len(CHUNK)):
                self.wfile.write(CHUNK[:LENGTH - position])
                self.wfile.flush()
                if drop and position + len(CHUNK) == LENGTH // 4:
                    if mode == "keyboard":
                        deadline = time.monotonic() + 12
                        while not (root / "keyboard-drop").exists() and time.monotonic() < deadline:
                            time.sleep(0.05)
                    self.connection.shutdown(socket.SHUT_RDWR)
                    return
                if mode == "slow" and position + len(CHUNK) == LENGTH // 4:
                    time.sleep(6)
                # Keep the resumed task visible long enough to sample its own
                # speed and byte counts, including when Range is ignored.
                if retrying and position - offset == 11 * len(CHUNK):
                    deadline = time.monotonic() + 8
                    while not (root / ("observed-" + mode)).exists() and time.monotonic() < deadline:
                        time.sleep(0.05)
                time.sleep(0.25 if mode == "slow" else (0.1 if retrying else 0.025))
        except (BrokenPipeError, ConnectionResetError):
            pass  # User cancellation closes an outstanding request.


def run(root, binary):
    app = root / "Local Update.app"
    executable = app / "Contents/MacOS/JiGuangVisionMac"
    executable.parent.mkdir(parents=True)
    shutil.copyfile(binary, executable)
    executable.chmod(0o755)
    bundle_id = "com.jiguang.updatetest." + uuid4().hex
    info = {
        "CFBundleIdentifier": bundle_id, "CFBundleVersion": "250",
        "CFBundleShortVersionString": "1.12.0", "CFBundlePackageType": "APPL",
        "CFBundleName": "本地更新回归", "CFBundleDevelopmentRegion": "zh-Hans",
        "CFBundleExecutable": executable.name,
    }
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    home = root / "home"
    temp = root / "tmp"
    home.mkdir()
    temp.mkdir()
    env = {
        "HOME": str(home), "CFFIXED_USER_HOME": str(home), "CFPREFERENCES_AVOID_DAEMON": "1",
        "TMPDIR": str(temp) + "/", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "JGV_ISOLATED_TOOL_DISCOVERY": "1",
    }
    for flags in [["--force", "--sign", "-"], ["--verify", "--deep", "--strict"]]:
        subprocess.run(["/usr/bin/codesign", *flags, app], check=True, timeout=15, env=env)
    (root / "mode").write_text("offer")
    events = root / "events"
    events.touch()
    with ThreadingHTTPServer(("127.0.0.1", 0), Feed) as server:
        server.root = root
        server.token = uuid4().hex
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{server.server_port}/{server.token}/update.json"
        appearance = os.environ.get("JGV_UI_SMOKE_APPEARANCE", "light")
        style = "Dark" if appearance == "dark" else "Light"
        args = ["-UpdateFeedURL", url, "-ApplePersistenceIgnoreState", "YES", "-AppleInterfaceStyle", style]
        driver = ["/usr/bin/swift", SCRIPTS / "update-local-tests.swift", root, bundle_id]
        # Fail before launching the app if the isolated home or argument domain
        # was not honored, or the runner has no Accessibility permission.
        try:
            subprocess.run([*driver, "preflight", *args], check=True, env=env, cwd=root, timeout=60)
            with (root / "app.log").open("w") as output, subprocess.Popen(
                [executable, *args], stdin=subprocess.DEVNULL, stdout=output, stderr=output,
                cwd=root, env=env,
            ) as process:
                try:
                    subprocess.run([*driver, str(process.pid), *args], check=True, env=env, cwd=root, timeout=180)
                    process.wait(timeout=8)
                    if process.returncode:
                        raise RuntimeError(f"测试应用退出码 {process.returncode}")
                finally:
                    if process.poll() is None:
                        process.kill()
                    process.wait(timeout=5)
        finally:
            server.shutdown()
            print(events.read_text(), end="")
            ls = Path("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
            if ls.exists():
                subprocess.run([ls, "-u", app], env=env, timeout=10, stdout=subprocess.DEVNULL)
            # AppKit can keep an empty saved-state folder in the Darwin temp
            # directory even with CFFIXED_USER_HOME and TMPDIR set.
            saved = root.parent / (bundle_id + ".savedState")
            if saved.is_dir():
                shutil.rmtree(saved)
        if (app / "Contents/Info.plist").read_bytes() != plistlib.dumps(info):
            raise RuntimeError("测试目标发生替换")
        cache = home / "Library/Caches" / bundle_id / "Updates"
        if not cache.is_dir() or list(cache.iterdir()):
            raise RuntimeError("更新暂存目录没有位于隔离家目录内或有残留")


if __name__ == "__main__":
    # AppKit saves a per-bundle state directory here independently of TMPDIR.
    parent = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True, timeout=5).strip()
    with tempfile.TemporaryDirectory(prefix="jgv-update-local-", dir=parent) as directory:
        try:
            run(Path(directory).resolve(), Path(sys.argv[1]).resolve(strict=True))
        except (subprocess.SubprocessError, RuntimeError, OSError) as error:
            log = Path(directory) / "app.log"
            if log.is_file():
                print(log.read_text(errors="replace")[-1600:], file=sys.stderr)
            sys.exit(f"本地更新验收失败：{error}")
