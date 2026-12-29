# Floe Agent 1.9.27 (454)

## 简体中文

出发前，先在地图上看清容易走错的路口。在“空间 → 工具箱 → 路线导航”选好目的地，点“添加途经点”安排中途经过的地点。打开“路线步骤”，点带地图图标的一步，就能在地图上预览转向点，用左右箭头查看前后路口。

- **提前看清连续转向。** 驾车时，如果同一路段上两个转向紧挨着，提示会带上转过第一个路口后还要走多远、接着怎么转。静音时可点“播一次”听下一步，听完仍保持静音。
- **看懂路线为什么没更新。** 导航会区分等待精确定位、确认偏航、正在重算和断网等待。出现“重试重算”时，可以手动再试。
- **在速度表查看本次行程。** 打开“定位与地图 → 速度表”，查看里程、计入时长、平均和最高速度。指南针显示屏幕朝向，可与 GPS 行进方向对照。定位不准的读数不计入行程，退出速度表会清零。
- **在附近设备间传文件。** 双方连接同一私有 IPv4 子网，在“文件 → 局域网传输”保持页面在前台。接收方手动开启接收，每次都要确认。Floe 可搜索附近开启接收的 Floe 设备。每次最多 32 个文件，合计不超过 2 GiB。收件箱里的文件可以分享或另存。与 LocalSend v2 互传时，请开启加密，在发送端手动输入接收端的 IPv4 地址和端口。
- **看懂路由跟踪结果。** 工具箱的 Traceroute 会列出已记录的跳数、超时跳数以及是否确认到达目标。可隐藏超时节点。个别节点超时不一定表示网络中断。

## English

Check tricky turns before you leave. In Space → Toolbox → Directions, choose a destination and tap Add stop to plan a stop along the way. Open Route steps and tap a step with a map icon to preview the turn. Use the arrows to look at the turns before and after it.

- **See two close turns together.** When two turns are close together on the same leg of a drive, guidance shows how far to go after the first turn and which way to turn next. While muted, tap Play once to hear the next direction and stay muted.
- **Know why a route hasn’t updated.** Guidance distinguishes waiting for an accurate location, checking whether you’re off route, recalculating and waiting for a connection. Tap Retry route when it appears to try again.
- **Track a trip in Speedometer.** Open Location and maps → Speedometer to see distance, tracked time, average speed and top speed. Compare the compass heading of the screen with your GPS course. Poor location readings are excluded. Closing Speedometer clears the trip.
- **Send files to a nearby device.** On the same private IPv4 subnet, keep Files → Local Network Transfer open in the foreground on both Floe devices. The recipient starts receiving manually and approves each transfer. Floe can find nearby Floe receivers. Send up to 32 files totaling up to 2 GiB per transfer. Share or save files from Inbox. For transfers with LocalSend v2, enable encryption and manually enter the receiver’s IPv4 address and port on the sending device.
- **Read Traceroute results at a glance.** See the number of hops recorded, how many timed out and whether the destination was reached. You can hide timed-out hops. A timeout at one hop doesn’t necessarily mean the connection is down.
