"""Pick an installed iOS runtime, preferring the requested device when available."""
import json
import re
import sys

candidates = []
for runtime, rows in json.load(sys.stdin)["devices"].items():
    version = re.search(r"\.iOS-(\d+)-(\d+)", runtime)
    if not version or int(version[1]) < 17:
        continue
    for device in rows:
        name = device["name"]
        if device.get("isAvailable", True) and name.startswith("iPhone"):
            candidates.append((name == "iPhone 13 mini", int(version[1]), int(version[2]), device["udid"]))
if not candidates:
    raise SystemExit("Install an iOS 17+ simulator runtime with an iPhone device.")
print(max(candidates)[-1])

