# SPDX-License-Identifier: MPL-2.0
"""One explicit local NetworkManager snapshot. Never query network identities."""

from floe_tools import Problem, require

_BUS = "org.freedesktop.DBus"
_NM = "org.freedesktop.NetworkManager"
_ROOT = "/org/freedesktop/NetworkManager"
_DEVICE = _NM + ".Device"
_RADIO = _DEVICE + ".Wireless"
_UNAVAILABLE = ("Wi-Fi status is unavailable from NetworkManager.",
                "暂时无法从 NetworkManager 读取 Wi-Fi 状态。")
_DENIED = ("The system denied access to Wi-Fi status.", "系统拒绝读取 Wi-Fi 状态。")
_CHANGED = ("Wireless status changed. Refresh to check again.", "无线状态已变化，请刷新后查看。")
_UNKNOWN = ("Unavailable", "不可用")


def available(ui):
    # Binding availability only. Opening the catalog must never touch the bus.
    return (isinstance(getattr(ui.gio, "DBusConnection", None), type)
            and hasattr(ui.gio.DBusCallFlags, "NO_AUTO_START"))


def _snapshot(gio, glib, bus, cancel):
    """Use a single owner and read each adapter independently, without proxy caches."""
    def call(destination, path, interface, method, args, expected):
        require(not cancel.is_cancelled(), *_UNAVAILABLE)
        reply = bus.call_sync(destination, path, interface, method, args, glib.VariantType.new(expected),
                              gio.DBusCallFlags.NO_AUTO_START, 650, cancel)
        require(not cancel.is_cancelled(), *_UNAVAILABLE)
        return reply.get_child_value(0)

    def owner():
        return call(_BUS, "/org/freedesktop/DBus", _BUS, "GetNameOwner",
                    glib.Variant("(s)", (_NM,)), "(s)").unpack()

    target = owner()
    require(target.startswith(":"), *_UNAVAILABLE)

    def devices():
        paths = call(target, _ROOT, _NM, "GetDevices", None, "(ao)").unpack()
        prefix = _ROOT + "/Devices/"
        require(len(paths) <= 64 and len(paths) == len(set(paths))
                and all(p.startswith(prefix) and p[len(prefix):].isdecimal() for p in paths), *_UNAVAILABLE)
        return sorted(paths)

    def read(path, interface, name, kind="u", *, optional=False):
        try:
            value = call(target, path, _BUS + ".Properties", "Get",
                         glib.Variant("(ss)", (interface, name)), "(v)").get_variant()
        except glib.Error as exc:
            if optional and gio.DBusError.get_remote_error(exc) == _BUS + ".Error.UnknownProperty":
                return None
            raise
        require(value.get_type_string() == kind, *_UNAVAILABLE)
        return value.unpack()

    def switches():
        return (read(_ROOT, _NM, "WirelessEnabled", "b"),
                read(_ROOT, _NM, "WirelessHardwareEnabled", "b"))

    paths = devices()
    wireless = [p for p in paths if read(p, _DEVICE, "DeviceType") == 2]
    enabled = switches() if wireless else None
    rows = []
    for path in wireless:
        state = read(path, _DEVICE, "State")
        mode = rate = None
        if state == 100 and all(enabled):
            mode = read(path, _RADIO, "Mode", optional=True)
            if mode == 2:  # Managed station only. A local hotspot is not a client connection.
                rate = read(path, _RADIO, "Bitrate", optional=True) or None
                require(read(path, _RADIO, "Mode", optional=True) == mode, *_CHANGED)
        rows.append((state, mode, rate))

    require(paths == devices(), *_CHANGED)
    for path, (state, _, _) in zip(wireless, rows):
        require(read(path, _DEVICE, "State") == state, *_CHANGED)
    require((not wireless or switches() == enabled) and owner() == target, *_CHANGED)
    return enabled, rows


def read_once(gio, glib, cancel):
    # A private local system-bus connection, no session bus or environment overrides.
    require(not cancel.is_cancelled(), *_UNAVAILABLE)
    flags = gio.DBusConnectionFlags
    try:
        bus = gio.DBusConnection.new_for_address_sync(
            "unix:path=/run/dbus/system_bus_socket",
            flags.AUTHENTICATION_CLIENT | flags.MESSAGE_BUS_CONNECTION, None, cancel)
        try:
            return _snapshot(gio, glib, bus, cancel)
        finally:
            bus.close(None, None, None)
    except glib.Error as exc:
        remote = gio.DBusError.get_remote_error(exc)
        if (remote in (_BUS + ".Error.AccessDenied", _BUS + ".Error.AuthFailed",
                       _BUS + ".Error.InteractiveAuthorizationRequired",
                       _NM + ".PermissionDenied", _NM + ".Device.PermissionDenied")
                or exc.matches(gio.io_error_quark(), gio.IOErrorEnum.PERMISSION_DENIED)):
            raise Problem(*_DENIED) from None
        raise Problem(*_UNAVAILABLE) from None


def describe(tr, snapshot):
    enabled, rows = snapshot
    if not rows:
        return tr("No Wi-Fi adapter detected.", "未检测到无线网卡。")
    if not enabled[1]:
        return tr("Wi-Fi is disabled by hardware.", "无线硬件开关已关闭。")
    if not enabled[0]:
        return tr("Wi-Fi is off.", "Wi-Fi 已关闭。")
    labels = {10: ("Unmanaged", "未托管"), 20: _UNKNOWN, 30: ("Not connected", "未连接"),
              110: ("Disconnecting", "正在断开"), 120: ("Connection failed", "连接失败")}
    lines = []
    for number, (state, mode, rate) in enumerate(rows, 1):
        label = labels.get(state, _UNKNOWN)
        if state in (40, 50, 60, 70, 80, 90):
            label = ("Connecting", "正在连接")
        elif state == 100:
            label = {1: ("Ad hoc mode", "自组网模式"), 2: ("Connected", "已连接"),
                     3: ("Hotspot mode", "热点模式"), 4: ("Mesh mode", "网状网络模式")}.get(mode, _UNKNOWN)
        line = tr("Wi-Fi adapter {}", "无线网卡 {}").format(number) + " · " + tr(*label)
        if state == 100 and mode == 2:
            value = f"{rate} kbit/s" if rate else "—"
            line += "\n" + tr("Link rate", "链路速率") + " · " + value
        lines.append(line)
    return "\n\n".join(lines)


class WiFiPage:
    def __init__(self, tool, index):
        self.tool, self.index = tool, index
        self.page = page = tool.panels[index]
        self.request = self.deadline = None
        ui, tr = tool.ui, tool.ui.tr
        page.append(ui.label(tr("Read the current wireless status once. Link rate is not an internet speed test.",
                                "手动读取当前无线状态。链路速率不代表实际网速。"), "small", True))
        self.result = ui.label("", wrap=True)
        self.start = ui.button(tr("Read Wi-Fi status", "读取 Wi-Fi 状态"), self.refresh, "network-wireless")
        self.again = ui.button(tr("Refresh", "刷新"), self.refresh, "view-refresh")
        self.stop = ui.button(tr("Cancel", "取消"), self.clear, "window-close")
        for widget in (self.start, self.again, self.stop, self.result):
            page.append(widget)
        self.clear()
        tool.interrupt[index] = self.clear
        page.connect("unmap", self.clear)
        tool.dialog.connect("unrealize", self.clear)

    def active(self):
        return (not self.tool.jobs.closed and self.tool.index == self.index
                and self.page.get_mapped() and self.tool.dialog.get_visible())

    def release(self):
        if self.deadline is not None:
            self.tool.ui.glib.source_remove(self.deadline)
            self.deadline = None
        if self.request is not None:
            request, self.request = self.request, None
            request.cancel()
            if self.tool.index == self.index:
                self.tool.jobs.cancel()

    def clear(self, *_):
        self.release()
        self.result.set_text("")
        self.start.set_visible(True)
        self.again.set_visible(False)
        self.stop.set_visible(False)

    def refresh(self):
        if not self.active():
            return
        self.release()
        ui = self.tool.ui
        request = self.request = ui.gio.Cancellable()
        self.result.set_text(ui.tr("Reading…", "正在读取…"))
        self.start.set_visible(False)
        self.again.set_visible(True)
        self.stop.set_visible(True)

        def work(event, _progress):
            require(not event.is_set() and not request.is_cancelled(), *_UNAVAILABLE)
            return read_once(ui.gio, ui.glib, request)

        def finish(value, problem):
            if self.request is not request:
                return
            self.request = None
            self.release()
            if self.active():
                self.stop.set_visible(False)
                self.result.set_text(ui.tr(str(problem), problem.chinese) if problem else describe(ui.tr, value))

        def timeout():
            if self.request is request:
                self.deadline = None
                self.release()
                if self.active():
                    self.stop.set_visible(False)
                    self.result.set_text(ui.tr("Read timed out. Try refreshing.", "读取超时，请刷新重试。"))
            return False

        self.deadline = ui.glib.timeout_add(4000, timeout)
        self.tool.jobs.run(work, finish)
