#!/usr/bin/env python3
"""Build the DriverKit target separately so the iOS SDK override cannot leak into IIG."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

def main():
    env = os.environ
    if env["PLATFORM_NAME"] != "iphoneos":
        return
    root = Path(__file__).resolve().parents[1]
    pack = root / "Modules/FloeToolbox/DriverKit/Packaging"
    target = Path(env["TARGET_BUILD_DIR"])
    app = target / env["WRAPPER_NAME"]
    if app.suffix != ".app" or not app.is_dir() or app.is_symlink():
        raise ValueError("Invalid host application")
    folder = app / "SystemExtensions"
    if folder.is_symlink():
        raise ValueError("Unsafe destination")
    folder.mkdir(exist_ok=True)
    if env.get("CODE_SIGNING_ALLOWED", "YES") != "NO":
        raise ValueError("Use the verified device packaging route for driver and host signing")
    clean = {k: env[k] for k in ("HOME","TMPDIR","USER","LANG","DEVELOPER_DIR") if k in env}
    clean["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    name = "FloeUSBSerialDriver.dext"
    with tempfile.TemporaryDirectory(dir=env["TARGET_TEMP_DIR"]) as scratch:
        output = Path(scratch) / "Driver"
        try:
            subprocess.run([sys.executable, "-B", str(pack / "build_usb_driver.py"), "--output", str(output),
                            "--version", env["MARKETING_VERSION"], "--build", env["CURRENT_PROJECT_VERSION"]],
                           check=True, env=clean)
        except subprocess.CalledProcessError:
            if (output / "build.log").is_file():
                print((output / "build.log").read_text(errors="replace")[-3500:], file=sys.stderr)
            raise
        # Apple 90939 requires the full identifier as the embedded wrapper
        # name. The executable and its dSYM retain the Xcode target name.
        wrapper = "org.floeagent.ios.FloeUSBSerialDriver.dext"
        old = folder / name
        if old.is_symlink():
            raise ValueError("Unsafe legacy driver output")
        if old.exists():
            shutil.rmtree(old)
        for source, dest in ((name + ".dSYM", target / (name + ".dSYM")), (name, folder / wrapper)):
            if dest.is_symlink():
                raise ValueError("Unsafe driver output")
            if dest.exists(): shutil.rmtree(dest)
            shutil.copytree(output / source, dest)

if __name__ == "__main__":
    main()
