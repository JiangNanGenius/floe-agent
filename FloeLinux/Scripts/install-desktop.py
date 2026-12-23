#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Install this bundle's optional, per-user desktop launcher."""

import os
from pathlib import Path


def main():
    if os.geteuid() == 0:
        raise SystemExit("Use your regular account / 请使用普通用户")
    bundle = Path(__file__).resolve().parents[1]
    cli = bundle / "floe-linux"
    icon = bundle / "public/brand.png"
    if not (cli.is_file() and icon.is_file() and (bundle / "Desktop/desktop.py").is_file()):
        raise SystemExit("Install from a device bundle / 请使用含设备组件的安装包")
    if not str(bundle).isprintable() or any(c in str(bundle) for c in ("%", '"', "\\", "`", "$")):
        raise SystemExit("Use a plain installation path / 请使用简单路径")
    folder = Path(os.getenv("XDG_DATA_HOME") or Path.home() / ".local/share") / "applications"
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / "org.floeagent.Workbench.desktop"
    body = f"""[Desktop Entry]
Version=1.0
Type=Application
Name=Floe Agent
GenericName=Task workbench
GenericName[zh_CN]=任务工作台
Icon={icon}
Exec="{cli}" desktop
Terminal=false
Categories=Office;Utility;
"""
    try:
        with target.open("x", encoding="utf-8") as f:
            f.write(body)
    except FileExistsError:
        if target.is_symlink() or not target.is_file() or target.read_text() != body:
            raise SystemExit("Launcher already exists / 已有不同的启动项")
    print(target)


if __name__ == "__main__":
    main()
