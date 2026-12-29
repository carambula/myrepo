"""Print an xcodebuild destination for an iPhone simulator this runner has."""
import json
import subprocess

data = json.loads(subprocess.check_output(
    ["xcrun", "simctl", "list", "devices", "available", "-j"], text=True
))
preferred = (
    "iPhone 17", "iPhone 16", "iPhone 16 Pro", "iPhone 16e",
    "iPhone 15", "iPhone 15 Pro", "iPhone 14",
)
names = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for device in devices:
        name = device.get("name", "")
        if device.get("isAvailable") and name.startswith("iPhone"):
            names.append(name)
available = list(dict.fromkeys(names))
chosen = next((name for name in preferred if name in available), None)
if chosen is None and available:
    chosen = available[-1]
if not chosen:
    raise SystemExit("No available iPhone simulator")
print(f"platform=iOS Simulator,name={chosen}")
