"""Build the Finder layout or verify a mounted, notarized Tentacle release image."""
import argparse
import filecmp
import os
import plistlib
import subprocess
import tempfile
import time
from pathlib import Path

from dmgbuild import build_dmg
from ds_store import DSStore
from mac_alias import Alias

BACKGROUND = Path(__file__).resolve().parents[1] / "Design" / "DMG" / "background.tiff"
WINDOW = ((160, 100), (576, 384))
ITEMS = {"Tentacle.app": (140, 197), "Applications": (436, 197)}
ICON_SIZE = 80


def _unmount_cleanly(mount_point):
    """Unmount via kernel umount(2) so unrelated DiskArbitration dissenters
    (e.g. a wedged Xcode Simulator) cannot block detaching our DMG.
    Never forces unmount: busy volumes still fail cleanly so callers can retry."""
    if os.path.ismount(mount_point):
        subprocess.run(["/sbin/umount", str(mount_point)], check=False)


def _eject_device(device, mount_points=(), retries=5):
    for attempt in range(retries):
        for mount_point in mount_points:
            _unmount_cleanly(mount_point)
        result = subprocess.run(["/usr/sbin/diskutil", "eject", device], check=False)
        if result.returncode == 0:
            return
        if attempt + 1 < retries:
            time.sleep(1)
    raise subprocess.CalledProcessError(result.returncode, result.args)


def create(app, image):
    mount_points = []

    def on_event(event):
        event_type = event.get("type")
        command = event.get("command")
        if event_type == "command::finished" and command == "diskutil::attach":
            output = event.get("output")
            if event.get("ret") == 0 and isinstance(output, dict):
                mount_points[:] = [
                    info["mount-point"]
                    for info in output.get("system-entities", [])
                    if info.get("mount-point")
                ]
        elif event_type == "command::start" and command == "diskutil::detach":
            for mount_point in mount_points:
                _unmount_cleanly(mount_point)

    build_dmg(str(image), "Tentacle", settings={
        "format": "UDZO",
        "files": [(str(app), "Tentacle.app")],
        "symlinks": {"Applications": "/Applications"},
        "background": str(BACKGROUND),
        "icon": str(app / "Contents/Resources/AppIcon.icns"),
        "window_rect": WINDOW,
        "icon_locations": ITEMS,
        "icon_size": ICON_SIZE,
        "text_size": 14,
        "default_view": "icon-view",
        "show_toolbar": False,
        "show_sidebar": False,
    }, lookForHiDPI=False, callback=on_event)


def verify_layout(volume):
    with DSStore.open(str(volume / ".DS_Store"), "r") as store:
        view = store["."]["icvp"]
        window = store["."]["bwsp"]
        expected_bounds = "{{%d, %d}, {%d, %d}}" % (*WINDOW[0], *WINDOW[1])
        if store["."]["icvl"] != (b"type", b"icnv") or view["arrangeBy"] != "none":
            raise ValueError("Finder must use manually positioned icons")
        if window["WindowBounds"] != expected_bounds or window["ShowToolbar"] or window["ShowSidebar"]:
            raise ValueError("Unexpected Finder window layout")
        if view["iconSize"] != ICON_SIZE or view["backgroundType"] != 2 or not view["backgroundImageAlias"]:
            raise ValueError("Unexpected Finder icon or background settings")
        background = Alias.from_bytes(view["backgroundImageAlias"])
        if background.volume.name != "Tentacle" or background.target.filename != ".background.tiff":
            raise ValueError("Finder background points outside the expected volume or file")
        for name, position in ITEMS.items():
            if store[name]["Iloc"] != position:
                raise ValueError(f"Unexpected Finder position for {name}")

    if not filecmp.cmp(volume / ".background.tiff", BACKGROUND, shallow=False):
        raise ValueError("Installer background differs from the release artwork")
    if (volume / "Applications").readlink() != Path("/Applications"):
        raise ValueError("Invalid Applications link")


def expected_arch_set(arch):
    mapping = {
        "arm64": {"arm64"},
        "x86_64": {"x86_64"},
        "universal": {"arm64", "x86_64"},
        "arm64+x86_64": {"arm64", "x86_64"},
        "x86_64+arm64": {"arm64", "x86_64"},
    }
    if arch not in mapping:
        raise ValueError(f"Unsupported architecture: {arch}")
    return mapping[arch]


def verify_architectures(app, arch):
    expected = expected_arch_set(arch)
    binaries = [
        app / "Contents/MacOS/Tentacle",
        app / "Contents/Helpers/tentacle-host",
        app / "Contents/Helpers/tentacle-pty-host",
        app / "Contents/Helpers/tentacle-power",
    ]
    tailscale_bin = app / "Contents/Frameworks/TailscaleKit.framework/Versions/A/TailscaleKit"
    if tailscale_bin.exists():
        binaries.append(tailscale_bin)
    for binary in binaries:
        if not binary.exists():
            raise ValueError(f"Missing expected binary in app bundle: {binary}")
        output = subprocess.check_output(["lipo", "-archs", str(binary)], text=True).strip()
        actual = set(output.split())
        if actual != expected:
            raise ValueError(
                f"Unexpected architectures for {binary.relative_to(app)}: "
                f"expected {sorted(expected)}, got {sorted(actual)}"
            )


def verify(image, build, bundle_id, arch=None):
    subprocess.run(["hdiutil", "verify", image], check=True)
    subprocess.run(["spctl", "--assess", "--type", "open", "--context",
                    "context:primary-signature", "--verbose=4", image], check=True)
    with tempfile.TemporaryDirectory(prefix="tentacle-mounted-") as mount:
        volume = Path(mount)
        attached = plistlib.loads(subprocess.check_output([
            "/usr/sbin/diskutil", "image", "attach", "--plist",
            "--readOnly", "--nobrowse", "--mountPoint", mount, str(image),
        ]))
        entities = attached["system-entities"]
        device = entities[0]["dev-entry"]
        mount_points = [info["mount-point"] for info in entities if info.get("mount-point")] or [mount]
        try:
            verify_layout(volume)
            app = volume / "Tentacle.app"
            with (app / "Contents/Info.plist").open("rb") as info_file:
                info = plistlib.load(info_file)
            if info["CFBundleVersion"] != build or info["CFBundleIdentifier"] != bundle_id:
                raise ValueError("Unexpected application in the installer")
            if arch:
                verify_architectures(app, arch)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            subprocess.run(["spctl", "--assess", "--type", "execute", "--verbose=4", app], check=True)
        finally:
            _eject_device(device, mount_points)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    builder = commands.add_parser("create")
    builder.add_argument("app", type=Path)
    builder.add_argument("image", type=Path)
    verifier = commands.add_parser("verify")
    verifier.add_argument("image", type=Path)
    verifier.add_argument("build")
    verifier.add_argument("--bundle-id", required=True)
    verifier.add_argument("--arch", default=None)
    args = parser.parse_args()
    if args.command == "create":
        create(args.app, args.image)
    else:
        verify(args.image, args.build, args.bundle_id, arch=args.arch)
