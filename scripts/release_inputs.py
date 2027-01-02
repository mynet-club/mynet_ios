"""Emit only validated, single-line values for GitHub Actions."""
import json
import plistlib
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
inputs = json.loads((root / "release-inputs.json").read_text())
inputs["gnb"] = (root / "gnb.revision").read_text().strip()
if not re.fullmatch(r"[0-9a-f]{8}", inputs.get("release_build", "")):
    raise SystemExit("Invalid MyNet release build")

# Admission binds this public beta to the audited source and release table.
if (inputs.get("gnb_scope") != "public-beta" or
        inputs.get("gnb_checkout") != "f52186e2110581038d11ade38cc573f45bce9bf0" or
        inputs["gnb"] != "1dd0a257834eb6c027b931f35a4feaf855147553" or
        inputs["components"]["gnb"] != "1.7.0-beta-rc.5" or
        inputs["components"]["gnb_protocol"] != "1.7.0"):
    raise SystemExit("Unapproved GNB public beta inputs")


for key in ("agent", "utc", "gnb"):
    if not re.fullmatch("[0-9a-f]{40}", inputs[key]):
        raise SystemExit(f"Invalid {key} revision")
for key in ("agent", "gnb", "gnb_protocol", "utc"):
    if not re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+(?:-[A-Za-z0-9.-]+)?", inputs["components"][key]):
        raise SystemExit(f"Invalid {key} component version")
if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?", inputs["version"]):
    raise SystemExit("Invalid version")
if type(inputs["build"]) is not int or inputs["build"] <= 43:
    raise SystemExit("Invalid build")
# Local Xcode builds and workflow archives must report the same identity.
for target in ("App", "PacketTunnel"):
    info = plistlib.loads((root / "gnb_ios" / target / "Info.plist").read_bytes())
    if (info.get("CFBundleVersion") != str(inputs["build"]) or
            info.get("CFBundleShortVersionString") != inputs["version"].split("-")[0]):
        raise SystemExit(f"{target} version differs from release-inputs.json")
for key in ("version", "build", "gnb", "agent", "utc"):
    print(f"{key}={inputs[key]}")
