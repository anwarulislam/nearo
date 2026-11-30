#!/usr/bin/env python3
"""Exercise two isolated Nearo TLS peers and the local clients without a GUI or phone."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
from uuid import uuid4

root = Path(__file__).resolve().parents[1]
scratch = root / ".build/headless"
build = ["swift", "build", "--package-path", str(root), "--scratch-path", str(scratch)]
rust_output = root / ".build/headless-rust"
subprocess.run(["cargo", "build", "-p", "nearo", "--locked", "--release", "--bin", "nearo", "--target-dir", str(rust_output)], cwd=root, check=True)
cli_binary = rust_output / "release/nearo"
subprocess.run(["cargo", "build", "-p", "nearo-desktop", "--locked"], cwd=root, check=True)
metadata = json.loads(subprocess.check_output(["cargo", "metadata", "--format-version", "1", "--no-deps"], cwd=root))
desktop = Path(metadata["target_directory"]) / "debug/nearo-desktop"
subprocess.run(build, check=True)
binaries = Path(subprocess.check_output(build + ["--show-bin-path"], text=True).strip())
profiles = ["test-" + uuid4().hex[:20] for _ in range(2)]
processes = {}
logs = {}


def cli(profile, *args, text=None, check=True):
    return subprocess.run([cli_binary, "--profile", profile, *args], input=text,
                          text=True, capture_output=True, check=check, timeout=8)


def status(profile):
    return json.loads(cli(profile, "status", "--json").stdout)


def wait(read):
    end = time.monotonic() + 12
    while time.monotonic() < end:
        result = read()
        if result:
            return result
        time.sleep(0.08)
    raise AssertionError("Timed out waiting for " + read.__name__)


def start(profile, web=False):
    processes[profile] = subprocess.Popen([binaries / "nearod", "--profile", profile, "--local-only",
                                           *(["--web"] if web else [])], stdout=logs[profile],
                                          stderr=subprocess.STDOUT)
    def service_ready():
        code = processes[profile].poll()
        if code is not None:
            raise RuntimeError(f"nearod exited with {code}: " + Path(logs[profile].name).read_text()[-2500:])
        return cli(profile, "status", check=False).returncode == 0
    wait(service_ready)


def stop(profile):
    process = processes.pop(profile)
    if process.poll() is None:
        process.terminate()
    assert process.wait(timeout=8) == 0


def http(link, path, body=None, **headers):
    url = urlsplit(link)
    origin = "http://" + url.netloc
    h = {"Authorization": "Bearer " + url.fragment, "Origin": origin, "Content-Type": "application/json"}
    h.update(headers)
    request = Request(origin + path, data=json.dumps(body).encode() if body is not None else None, headers=h)
    try:
        with urlopen(request, timeout=4) as response:
            return response.status, response.read()
    except HTTPError as failure:
        return failure.code, failure.read()


def exercise(a, b):
    start(a, web=True)
    start(b)
    first, second = status(a), status(b)
    aid, bid = first["identity"], second["identity"]
    assert all(re.fullmatch(r"[0-9a-f]{32}", identity) for identity in (aid, bid))
    assert aid != bid and first["port"] != second["port"]
    assert json.loads(cli(a, "devices", "--json").stdout) == []
    assert cli(b, "web", check=False).returncode != 0
    duplicate = subprocess.run([binaries / "nearod", "--local-only", "--profile", a], capture_output=True, timeout=4)
    assert duplicate.returncode != 0 and b"already owns" in duplicate.stderr
    link = wait(lambda: cli(a, "web", check=False).stdout.strip())
    assert http(link, "/")[0] == 200 and http(link, "/console.js")[0] == 200
    assert http(link, "/api/v1/status", Authorization="")[0] == 401
    for route in ["/api/v1/files", "/api/v1/photos/preview"]:
        assert http(link, route, Authorization="")[0] == 401
        assert http(link, route + "?device=unknown")[0] == 409
    assert http(link, "/api/v1/status", Host="other.invalid")[0] == 403
    assert http(link, "/api/v1/command", {"action": "ring", "device": bid}, Origin="http://other.invalid")[0] == 403

    def connect():
        cli(b, "connect", "--device", aid, "--host", "127.0.0.1", "--port", str(first["port"]))
        wait(lambda: any(d["id"] == bid and d["status"] == "Nearby" for d in status(a)["devices"]))

    def challenge():
        cli(b, "pair", "--device", aid)
        incoming = wait(lambda: json.loads(http(link, "/api/v1/status")[1])["challenges"])[0]
        outgoing = status(b)["challenges"][0]
        assert incoming["device"] == bid and incoming["incoming"]
        assert not outgoing["incoming"] and outgoing["code"] == incoming["code"] and len(incoming["code"]) == 8
        return incoming["id"]

    connect()
    assert cli(a, "ring", "--device", bid, check=False).returncode != 0
    assert cli(a, "files", "list", "--device", bid, check=False).returncode != 0
    old = challenge()
    cli(a, "decline", "--device", bid, "--challenge", old)
    wait(lambda: not status(b)["devices"])
    connect()
    new = challenge()
    assert old != new
    for identifier, expected in [(old, 409), (new, 200), (new, 409)]:
        assert http(link, "/api/v1/command", {"action": "accept", "device": bid, "challenge": identifier})[0] == expected
    wait(lambda: any(d["status"] == "Connected" for d in status(b)["devices"]))
    cli(a, "ring", "--device", bid)
    cli(a, "clipboard", "--device", bid, text="integration test")
    assert http(link, "/api/v1/command", {"action": "ring", "device": bid})[0] == 200
    # Each invocation closed its socket or HTTP connection. The session outlives all clients.
    assert status(a)["devices"][0]["status"] == "Connected"
    wait(lambda: Path(logs[b].name).read_text().count("Received kdeconnect.findmyphone.request from paired peer") == 2)
    stop(b)
    wait(lambda: status(a)["devices"][0]["status"] == "Offline")
    assert cli(a, "ring", "--device", bid, check=False).returncode != 0
    assert json.loads(cli(a, "devices", "--json").stdout) == json.loads(http(link, "/api/v1/devices")[1])
    log = Path(logs[b].name).read_text()
    assert log.count("Received kdeconnect.findmyphone.request from paired peer") == 2
    assert "Received kdeconnect.clipboard from paired peer" in log and "integration test" not in log
    start(b)
    assert status(b)["identity"] == bid
    cli(b, "connect", "--device", aid, "--host", "127.0.0.1", "--port", str(first["port"]))
    wait(lambda: status(a)["devices"][0]["status"] == "Connected")
    assert status(b)["challenges"] == []
    print("PASS: isolated identities, exclusive owner, private web access, pairing codes, stale decisions, "
          "targeted packets, disconnect and trusted restart")


def standalone_interop(profile, directory):
    # This peer presents the X.509 v1 identity used by existing Mac profiles.
    process = subprocess.Popen([desktop, "--browser", "--local-only", "--profile-dir", directory],
                               stdout=subprocess.PIPE, text=True)
    try:
        link = process.stdout.readline().strip()
        def snapshot(page="Overview"):
            code, data = http(link, "/api/state?page=" + page)
            assert code == 200
            return json.loads(data)
        native_id = status(profile)["identity"]
        settings = snapshot("Settings")["settings"]
        desktop_id = settings["identity"]
        cli(profile, "connect", "--device", desktop_id, "--host", "127.0.0.1", "--port", str(settings["port"]))
        wait(lambda: snapshot()["devices"])
        cli(profile, "pair", "--device", desktop_id)
        challenge = wait(lambda: snapshot().get("request"))
        assert challenge["code"] == status(profile)["challenges"][0]["code"]
        assert http(link, "/api/action", {"name": "acceptPair", "device": native_id, "id": native_id,
                                          "text": challenge["code"], "value": challenge["fingerprint"]})[0] == 200
        wait(lambda: snapshot()["devices"][0]["online"])
        log = Path(logs[profile].name)
        count = lambda: log.read_text().count("Received kdeconnect.findmyphone.request from paired peer")
        previous = count()
        assert http(link, "/api/action", {"name": "ring", "device": native_id})[0] == 200
        wait(lambda: count() > previous)
        assert http(link, "/api/state", Authorization="")[0] == 401
        assert len(snapshot("Settings")["themeOptions"]) == 13
        print("PASS: native and Rust desktop peers agree on pairing codes and exchange paired packets")
    finally:
        process.terminate()
        process.wait(timeout=8)


with tempfile.TemporaryDirectory() as temporary:
    try:
        for name in profiles:
            logs[name] = open(Path(temporary) / name, "a")
        exercise(*profiles)
        standalone_interop(profiles[0], Path(temporary) / "desktop")
    finally:
        for name, process in list(processes.items()):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        for name in profiles:
            logs[name].close()
            subprocess.run(["defaults", "delete", "com.nearo.foreground." + name], capture_output=True)
            shutil.rmtree(Path.home() / "Library/Application Support/Nearo/Profiles" / name, ignore_errors=True)
            for ext in [".sock", ".lock"]:
                (Path("/private/tmp") / ("nearo-control-" + str(os.getuid())) / (name + ext)).unlink(missing_ok=True)
