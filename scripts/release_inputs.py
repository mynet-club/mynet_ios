"""Emit only validated, single-line values for GitHub Actions."""
import json
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
inputs = json.loads((root / "release-inputs.json").read_text())
inputs["gnb"] = (root / "gnb.revision").read_text().strip()
for key in ("agent", "utc", "gnb"):
    if not re.fullmatch("[0-9a-f]{40}", inputs[key]):
        raise SystemExit(f"Invalid {key} revision")
for key in ("agent", "gnb", "gnb_protocol", "utc"):
    if not re.fullmatch(r"[0-9]+[.][0-9]+[.][0-9]+(?:-[A-Za-z0-9.-]+)?", inputs["components"][key]):
        raise SystemExit(f"Invalid {key} component version")
if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[a-zA-Z0-9.-]+)?", inputs["version"]):
    raise SystemExit("Invalid version")
if type(inputs["build"]) is not int or inputs["build"] <= 0:
    raise SystemExit("Invalid build")
for key in ("version", "build", "gnb", "agent", "utc"):
    print(f"{key}={inputs[key]}")
