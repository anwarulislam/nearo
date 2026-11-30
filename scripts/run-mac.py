#!/usr/bin/env python3
"""Run Cargo's Mac GUI as a menu bar app. Keep other Cargo executables ordinary."""
import fcntl
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

binary = Path(sys.argv[1]).resolve()
args = sys.argv[2:]
if binary.name != "nearo-desktop" or any(arg in args for arg in ("--browser", "--serve", "--help", "-h")):
    os.execv(binary, [str(binary), *args])

root = Path(__file__).resolve().parents[1]
app = binary.parent / "Nearo Dev.app"
contents = app / "Contents"
main = contents / "MacOS" / "Nearo"
source_info = root / "Nearo" / "Info.plist"
with (binary.parent / ".nearo-cargo.lock").open("a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    stamp = binary.parent / ".nearo-cargo-build"
    inputs = (binary, source_info, Path(__file__))
    key = repr([(p.stat().st_mtime_ns, p.stat().st_size) for p in inputs])
    if not main.exists() or not stamp.exists() or stamp.read_text() != key:
        main.parent.mkdir(parents=True, exist_ok=True)
        info = plistlib.loads(source_info.read_bytes())
        info.update(CFBundleIdentifier="com.anwar.Nearo.cargo", CFBundleDisplayName="Nearo Dev", CFBundleName="Nearo Dev")
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        with tempfile.TemporaryDirectory(dir=binary.parent) as stage:
            image = Path(stage) / "Nearo"
            shutil.copy2(binary, image)
            os.replace(image, main)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", app], check=True)
        stamp.write_text(key)

# Preserve the standalone Cargo profile and keep the installed app independent.
profile = Path.home() / "Library/Application Support/Nearo/desktop"
os.execv(main, [str(main), "--profile-dir", str(profile), *args])
