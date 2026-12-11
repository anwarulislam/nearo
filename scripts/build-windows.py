"""Package the release binaries in a per-user Windows installer with Inno Setup 6."""
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess

root = Path(__file__).resolve().parents[1]


def write_icon(destination):
    # ICO entries can point directly to the PNGs already used by the Mac app.
    icons = root / "Nearo/Assets.xcassets/AppIcon.appiconset"
    sizes = [16, 32, 64, 128, 256]
    offset = 6 + 16 * len(sizes)
    entries = bytearray(struct.pack("<HHH", 0, 1, len(sizes)))
    images = bytearray()
    for size in sizes:
        name = "icon_32x32@2x.png" if size == 64 else f"icon_{size}x{size}.png"
        png = (icons / name).read_bytes()
        dimension = size if size < 256 else 0
        entries.extend(struct.pack("<BBBBHHII", dimension, dimension, 0, 0, 1, 32,
                                   len(png), offset + len(images)))
        images.extend(png)
    destination.write_bytes(entries + images)


def main():
    metadata = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--locked", "--no-deps", "--format-version=1"], cwd=root
    ))
    version = next(p["version"] for p in metadata["packages"] if p["name"] == "nearo-desktop")
    if os.environ.get("GITHUB_REF") == "refs/heads/rust":
        version += "-beta." + os.environ["GITHUB_RUN_NUMBER"]
    write_icon(root / "target/release/Nearo.ico")
    compiler = shutil.which("ISCC.exe") or Path(os.environ["ProgramFiles(x86)"]) / "Inno Setup 6/ISCC.exe"
    subprocess.run([compiler, f"/DNearoVersion={version}", "scripts/windows.iss"], cwd=root, check=True)


if __name__ == "__main__":
    main()
