# Floe USB DriverKit packaging / USB 串口驱动打包

## Build the driver / 独立构建

With Xcode 27.2 and XcodeGen installed, run at the repository root. Use a **new output directory outside the checkout**. Supply the actual host version/build when staging a candidate.
在仓库根目录执行，使用仓库外的新目录。以下为独立构建示例，候选版本需要与宿主的版本及构建号一致。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
pkg=FloeAgent/Modules/FloeToolbox/DriverKit/Packaging
python3 -B "$pkg/build_usb_driver.py" --check
python3 -B "$pkg/test_prepare_usb_driver.py"
python3 -B "$pkg/build_usb_driver.py" \
  --output "$HOME/Library/Caches/CodexBuild/FloeAgent/usb/27B52/driver-$(date +%s)" \
  --version 1.9.2 --build 430
```

The isolated project uses the same XcodeGen fragment as the host. The script verifies both generated IIG classes, framework dependencies, the arm64 DRIVERKIT load command, minimum version, localization and all personalities. Output includes `FloeUSBSerialDriver.dext`, its dSYM, `build.log` and `receipt.json`. The script does not request profiles or perform distribution signing.
独立工程使用与宿主相同的 XcodeGen 片段，检查两个 IIG 类、框架、arm64 DRIVERKIT 平台、最低版本、本地化和完整匹配表。输出含驱动包、符号、构建日志及回执。此过程不申请描述文件或执行分发签名。

## Include in the host / 接入宿主工程

```yaml
include:
  - path: Modules/FloeToolbox/DriverKit/Packaging/driver-target.yml
    relativePaths: false
```

The consuming project sets team, profile, `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` on FloeUSBSerialDriver, and embeds the device build under `SystemExtensions/org.floeagent.ios.FloeUSBSerialDriver.dext`. XcodeGen uses a macOS placeholder with explicit `SDKROOT` and `SUPPORTED_PLATFORMS` set to driverkit. The linked driver targets DriverKit 25.0. With Xcode 27.2 a 26.0 deployment setting produced a 27.0 binary. Check the actual Mach-O minimum. iPadOS 26 installation and activation still need separate qualification.
宿主工程给驱动目标设置团队、描述文件、版本和构建号，并把设备驱动嵌入 `SystemExtensions/org.floeagent.ios.FloeUSBSerialDriver.dext`。驱动的最低版本为 DriverKit 25.0。Xcode 27.2 会把 26.0 部署设置提升为 27.0，须以 Mach-O 回读为准。iPadOS 26 的安装与启用需要另行验收。

## Scope / 匹配范围

`matches.common.json` supplies seven fields used by the service and runtime descriptor check. The signing entitlement uses only the four approved vendor IDs. There is no wildcard or generic CDC match. After a reviewed change, run `python3 -B "$pkg/build_usb_driver.py" --write-inputs` and inspect the generated XML and C++ diff. The read-only `--check` rejects divergence. A vendor grant alone cannot prove that the actual distribution profile authorizes the requested entitlement.
`matches.common.json` 的七个整数描述符用于服务匹配和运行时核验。签名权限按四个已获准的厂商编号申请。不使用通配符或通用 CDC 匹配。经评审修改匹配表后，使用 `--write-inputs` 重新生成 XML 和 C++ 并检查差异。只读 `--check` 可发现偏差。厂商编号获批后仍需独立核对分发描述文件。

`prepare_usb_driver.py` remains available for reviewing candidate configurations in a fresh directory via `--app-root FloeAgent --output <directory>`. It defaults to zero matches. The release input is the checked-in target fragment.
旧的 `prepare_usb_driver.py` 仍可用来检查候选配置，默认匹配表为空。实际构建使用仓库中的目标片段。

[USB transport entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.driverkit.transport.usb) · [Apple iPad drivers](https://developer.apple.com/documentation/driverkit/creating-drivers-for-ipados)
