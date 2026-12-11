"""Check a fresh install, upgrade, CLI connection and uninstall on the Windows CI runner."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import time
import winreg


def user_path():
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
        try:
            path, _ = winreg.QueryValueEx(key, "Path")
        except FileNotFoundError:
            return ""
        return winreg.ExpandEnvironmentStrings(path)


def run_setup(executable):
    subprocess.run([executable, "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART"],
                   timeout=90, check=True)


def test_installed_app(app):
    # A terminal started after installation inherits the updated user PATH.
    os.environ["PATH"] += os.pathsep + user_path()
    cli = shutil.which("nearo")
    assert cli and Path(cli).samefile(app / "bin/nearo.exe"), "nearo is missing from PATH"
    subprocess.run(["nearo", "--help"], check=True, timeout=10)
    desktop = subprocess.Popen([app / "nearo-desktop.exe", "--browser", "--local-only"],
                               stdout=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if desktop.poll() is not None:
                raise RuntimeError(f"Desktop exited during startup ({desktop.returncode})")
            status = subprocess.run(["nearo", "status"], capture_output=True, timeout=10)
            if status.returncode == 0:
                assert json.loads(status.stdout)["identity"]
                return
            time.sleep(0.5)
        raise RuntimeError("nearo status could not reach the installed desktop app")
    finally:
        desktop.terminate()
        desktop.wait(timeout=10)


if os.environ.get("GITHUB_ACTIONS") != "true":
    raise SystemExit("Run this installation test on a disposable Windows CI runner.")

installer = Path("dist/Nearo-Setup.exe").resolve()
app = Path(os.environ["LOCALAPPDATA"]) / "Programs/Nearo"
before = user_path()
run_setup(installer)
try:
    run_setup(installer)
    entries = [Path(entry) for entry in user_path().split(";")]
    assert entries.count(app / "bin") == 1, "Reinstallation should add exactly one CLI path"
    test_installed_app(app)
finally:
    run_setup(app / "unins000.exe")
assert user_path().rstrip(";") == before.rstrip(";"), "Uninstall changed unrelated PATH entries"
assert not (app / "bin/nearo.exe").exists()
assert not (app / "nearo-desktop.exe").exists()
print("Verified Windows install, reinstall, desktop connection via nearo status, and uninstall.")
