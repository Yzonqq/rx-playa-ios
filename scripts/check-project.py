"""Check source membership before compilation and the actual arm64 inputs after it."""
import json
from pathlib import Path
import plistlib
import sys

root = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def verify_plist(path, built=False):
    with path.open("rb") as stream:
        info = plistlib.load(stream)
    require("audio" in info.get("UIBackgroundModes", []), "Missing background audio mode")
    require(not info.get("NSAppTransportSecurity", {}).get("NSAllowsArbitraryLoads"),
            "Unexpected global ATS exception")
    if built:
        require(info["CFBundleExecutable"] == "RXPlaya", "Wrong executable")
        require(bool(info.get("YandexMusicClient")), "Missing YandexMusicClient")
        for key in ("YandexMusicClient", "YouTubeAPIKey", "SpotifyClientID", "GoogleIOSClientID",
                    "VKAudioClientID", "SoundCloudPublicClientID", "RXMusicBackend"):
            require("$(" not in info.get(key, ""), f"Unexpanded build setting for {key}")


def check_inputs(derived, expected):
    intermediates = derived / "Build/Intermediates.noindex/RXPlaya.build/Release-iphoneos/RXPlaya.build"
    inputs = set()
    for path in intermediates.rglob("*OutputFileMap.json"):
        for key in json.loads(path.read_text()):
            if key.endswith(".swift"):
                inputs.add(Path(key).resolve())
    for path in intermediates.rglob("*.SwiftFileList"):
        for line in path.read_text().splitlines():
            item = line.strip().strip('"').replace("\\ ", " ")
            if item.endswith(".swift"):
                inputs.add(Path(item).resolve())
    if not inputs:
        # Xcode can use an integrated driver without a persisted file list.
        print("No persistent compiler input list. Checked generated project membership.")
        return
    missing = expected - inputs
    require(not missing, "Missing from Release compiler inputs: " + ", ".join(map(str, sorted(missing))))


verify_plist(root / "Info.plist")
project = (root / "RXPlaya.xcodeproj/project.pbxproj").read_text()
for folder in ("Sources", "Tests"):
    files = sorted((root / folder).rglob("*.swift"))
    require(files, f"No Swift sources in {folder}")
    missing = [str(p.relative_to(root)) for p in files if p.name not in project]
    require(not missing, "Missing Swift files in XcodeGen project: " + ", ".join(missing))
    print(f"{folder} · {len(files)} Swift files")

if len(sys.argv) == 3:
    verify_plist(Path(sys.argv[1]) / "Info.plist", built=True)
    check_inputs(Path(sys.argv[2]), {p.resolve() for p in (root / "Sources").rglob("*.swift")})
