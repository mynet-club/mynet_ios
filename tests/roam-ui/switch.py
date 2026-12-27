"""Run one Wi-Fi change using the signed test host already on the phone."""
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("state", choices=["on", "off"])
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    device = os.environ.get("TEST_UDID")
    if not device or not all(c in "0123456789abcdefABCDEF-" for c in device):
        parser.error("Set TEST_UDID to the USB test device identifier")
    manifest = plistlib.loads(args.manifest.read_bytes())
    test = manifest["RoamUITests"]
    if test.get("TestHostBundleIdentifier") != "club.mynet.roamdebug.xctrunner":
        parser.error("Unexpected test host")
    # test-without-building alone still reinstalls the runner, which may
    # trigger another online developer verification after changing networks.
    test["UseDestinationArtifacts"] = True
    test["TestBundleDestinationRelativePath"] = test.pop("TestBundlePath")
    test.pop("TestHostPath", None)
    test.pop("UITargetAppPath", None)
    test["UITargetAppBundleIdentifier"] = "club.mynet.gnb"
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "Roam.xctestrun"
        path.write_bytes(plistlib.dumps(manifest))
        # On back-to-back switches XCTest can stall waiting for Settings to
        # become idle if it also has to move it to the foreground.
        subprocess.run(["xcrun", "devicectl", "device", "process", "launch",
                        "--device", device, "com.apple.Preferences"], check=True)
        cmd = ["xcodebuild", "test-without-building", "-xctestrun", str(path),
               "-destination", "platform=iOS,id=" + device,
               "-parallel-testing-enabled", "NO",
               "-only-testing:RoamUITests/Roam/testWifi" + args.state.title()]
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True) as proc:
            for line in proc.stdout:
                print(line, end="", flush=True)
                if any(msg in line.lower() for msg in (
                        "could not be launched", "unable to launch", "failed to launch",
                        "invalid code signature", "device is locked", "failed to start")):
                    proc.terminate()
                    return 1
            return proc.wait()


if __name__ == "__main__":
    raise SystemExit(main())
