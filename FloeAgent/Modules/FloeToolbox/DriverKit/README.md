# Floe USB serial driver for iPadOS / iPadOS USB 串口驱动

[Driver inputs and independent build / 驱动配置与独立构建](Packaging/README.md)

The DriverKit target combines the service and its exclusive user client, both IIG class implementations, the shared wire validator and the USB control/bulk backend. It publishes a service only after checking the device, active configuration, interface and bulk endpoints. The 21 descriptor tuples in `Packaging/matches.common.json` cover 11 VID/PID candidates in FTDI, CP210x, CH340/CH341 and PL2303 families. Actual hardware revisions and compatibility require a device test.

驱动使用独占客户端，包含两个 IIG 类的生成实现、共享的消息校验器和 USB 控制及批量传输后端。发布服务前会核对设备、活动配置、接口和批量传输端点。匹配表覆盖四个厂商的 11 个候选产品，共 21 条接口描述符。实际芯片修订和兼容性仍要用真机确认。

- The App verifies the selected service, opens user-client type 0 and uses method selector 0. INFO returns the device identity and generation. Subsequent requests must carry that generation and strictly increasing request IDs. Stop/detach invalidates transfers.
- 宿主核对用户所选服务，使用客户端类型 0 和方法 0。INFO 返回设备信息和连接代次。后续请求须携带对应代次和递增的请求编号。停止服务或断开设备会结束传输。
- Distribution requires the matching host and driver entitlements, provisioning profiles, signed nested payload, iPadOS driver approval in Settings and real hardware. No macOS SystemExtensions activation or downloadable driver is used.
- 分发须具备对应的宿主与驱动权限、描述文件、嵌套包签名，以及 iPadOS 设置中的驱动授权。实际收发仍需连接硬件验证。

[Apple iPad drivers](https://developer.apple.com/documentation/driverkit/creating-drivers-for-ipados) · [DriverKit entitlements](https://developer.apple.com/documentation/driverkit/requesting-entitlements-for-driverkit-development) · [USB research](../../../../docs/FLOE_USB_SERIAL_REUSE_RESEARCH.zh-CN.md)
