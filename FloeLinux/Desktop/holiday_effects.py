# SPDX-License-Identifier: MPL-2.0
"""Local GTK shell theme, welcome ornament and calendar lifecycle."""

from datetime import datetime
import math
import time

import desktop_preferences as prefs
import theme_catalog as catalog
import theme_scene as scene
import theme_ambient as ambient


def stylesheet(theme, dark):
    light, night, primary, secondary, _ = theme.palette
    radius = 9 if theme.corners == "compact" else 20
    wash = theme.wash / 100
    ink = "#" + (night if dark else light)
    contrast = "#14161a" if dark else "#ffffff"
    fill = f"alpha({ink},.12)" if theme.surface == "soft" else "transparent"
    edge = f"inset 3px 0 {ink}" if theme.surface == "soft" else f"inset 0 0 0 1px {ink}"
    glow = f"0 0 0 3px alpha({ink},.082)" if theme.interaction == "glow" else "none"
    # Explicit shell selectors. Do not recolour user content, icons in cards or action dialogs.
    return f"""
    .floe .workspace-bar, .floe .holiday-settings-bar {{
        background-color: @canvas;
        background-image: linear-gradient(108deg, alpha(#{primary},{wash*.52:.3f}), alpha(#{secondary},{wash:.3f}) 65%, alpha(#{primary},{wash*1.35:.3f}));
        border-bottom-color: alpha({ink},.37);
    }}
    .floe .workspace-rail, .floe.holiday-settings .rail {{
        border-right-color: alpha({ink},.27);
        background-image: linear-gradient(to bottom, alpha(#{primary},{wash:.3f}), transparent 38%);
    }}
    .floe .workspace-rail button.selected, .floe.holiday-settings .rail button.selected,
    .floe .workspace-bar .segmented button.selected, .floe .filterbar button.selected {{
        background: {fill}; border-radius: {radius}px; box-shadow: {edge};
    }}
    .floe .workspace-rail button image, .floe .workspace-input button.workspace-action image, .floe.holiday-settings .rail button.selected image,
    .floe .workspace-bar button:not(:disabled) image, .floe .rail-head button image {{ color: {ink}; }}
    .floe .workspace-rail button.nav-link.active, .floe button.workspace-send {{
        background: {ink}; color: {contrast}; border-radius: {radius}px;
    }}
    .floe .workspace-rail button.nav-link.active image, .floe button.workspace-send image {{
        color: {contrast};
    }}
    .floe .workspace-messages label.pill {{ background: alpha({ink},.095); }}
    .floe .workspace-input {{
        border-radius: {radius}px; border-color: mix(@line, {ink}, .14);
        background: linear-gradient(115deg, alpha(#{primary},{wash*.46:.3f}), transparent 55%, alpha(#{secondary},{wash*.6:.3f}));
    }}
    .floe .workspace-input:focus-within {{
        border-color: mix(@line, {ink}, .32); box-shadow: {glow};
    }}
    """


def local_now():
    time.tzset()
    return datetime.now()


def position(motion, phase):
    # A small damped swing or lift. At rest the centre is (44, 8) on a 52px logo.
    if motion == "none" or not 0 < phase < 1:
        return 32, -4
    envelope = math.sin(math.pi * phase) * (1 - .55 * phase)
    if motion == "sway":
        return 32 + 3.5 * envelope * math.sin(3 * math.pi * phase), -4
    if motion == "pulse":
        return 32, -4 - 4 * envelope * abs(math.sin(2 * math.pi * phase))
    return 32, -4 - 3 * envelope


class Welcome:
    def __init__(self, window, ui, logo):
        self.window, self.ui = window, ui
        gtk = ui.gtk
        self.view = gtk.Overlay(halign=gtk.Align.CENTER, overflow=gtk.Overflow.VISIBLE)
        self.view.set_child(logo)
        self.layer = gtk.Fixed(halign=gtk.Align.START, valign=gtk.Align.START, overflow=gtk.Overflow.VISIBLE,
                               can_target=False, visible=False)
        self.view.add_overlay(self.layer)
        self.badge = gtk.Image(pixel_size=24)
        self.layer.put(self.badge, 32, -4)
        self.view.set_clip_overlay(self.layer, False)
        self.button = gtk.Button(has_frame=False, focus_on_click=False, visible=False)
        self.button.add_css_class("holiday-replay")
        self.button.update_property([gtk.AccessibleProperty.LABEL], [ui.tr("Replay holiday effect", "重播节日彩蛋")])
        self.button.connect("clicked", self.replay)
        self.view.add_overlay(self.button)
        self.ribbon = scene.widget_class()()
        self.ribbon.set_hexpand(True)
        self.ribbon.spread = True
        self.dialog_ribbons = set()
        self.listeners = set()
        self.daily = self.current = catalog.FLOE
        self.assets = (None, None, None)
        self.automatic = True
        self.ambient_choice = "auto"
        self.timer = self.tick = 0
        self.settings = gtk.Settings.get_default()
        self.motion = self.settings.connect("notify::gtk-enable-animations", self.refresh)
        window.win.connect("map", self.refresh)
        window.win.connect("unmap", self.hide)
        window.win.connect("notify::is-active", self.refresh)

    def settings_header(self, dialog):
        head = dialog.get_titlebar().get_child()
        head.add_css_class("holiday-settings-bar")
        dialog.add_css_class("holiday-settings")
        picture = scene.widget_class()()
        head.insert_child_after(picture, head.get_first_child())
        self.dialog_ribbons.add(picture)
        dialog.connect("unrealize", lambda *_: self.dialog_ribbons.discard(picture))
        picture.configure(self.current, self.assets)

    def scene(self, theme):
        if theme == self.current:
            return
        assets = scene.images(self.ui.gdk, theme)
        self.stop()
        self.current, self.assets = theme, assets
        if assets[1]:
            self.badge.set_from_paintable(assets[1])
        for widget in [self.ribbon, *self.dialog_ribbons]:
            widget.configure(theme, assets)
        self.window.theme()

    def styles(self, dark):
        return stylesheet(self.current, dark) if self.current != catalog.FLOE else ""

    def close(self):
        self.settings.disconnect(self.motion)
        self.listeners.clear()
        self.window.ambient.close()
        self.hide()

    def stop(self):
        if self.tick:
            self.window.win.remove_tick_callback(self.tick)
            self.tick = 0
        self.layer.move(self.badge, 32, -4)
        self.ribbon.phase = 1.
        self.ribbon.queue_draw()

    def hide(self, *_):
        if self.timer:
            self.ui.glib.source_remove(self.timer)
            self.timer = 0
        self.stop()
        self.button.set_visible(False)
        self.layer.set_visible(False)

    def wake(self):
        self.timer = 0
        self.refresh()
        return False

    def refresh(self, *_):
        w = self.window
        if w.closed or not w.win.get_mapped():
            self.hide()
            return
        now = local_now()
        day = now.strftime("%Y%m%d")
        if self.timer:
            self.ui.glib.source_remove(self.timer)
        self.timer = self.ui.glib.timeout_add(60020 - now.second * 1000 - now.microsecond // 1000, self.wake)
        start = False
        try:
            state, _ = prefs.themes(w.root)
            self.automatic = state["enabled"]
            self.ambient_choice = state["ambient"]
            self.daily, effective = catalog.resolve(state["packages"], state["daily"], self.automatic, day)
            self.scene(effective)
            animate = self.can_play()
            if animate and w.win.is_active() and day not in state["played"]:
                _, start = prefs.themes(w.root, day=day)
        except (ImportError, OSError, ValueError, RecursionError, prefs.Reject, self.ui.glib.Error):
            self.ambient_choice = "none"
            self.daily = catalog.FLOE
            self.scene(catalog.FLOE)
            animate = False
        w.ambient.configure(self.current, self.ambient_choice)
        if not animate or not w.win.is_active():
            self.stop()
        self.layer.set_visible(self.assets[1] is not None)
        self.button.set_visible(animate)
        for notify in list(self.listeners):
            notify()
        if start:
            self.play()

    def can_play(self):
        return (self.current.palette[-1] != "none" and self.settings.get_property("gtk-enable-animations")
                and bool(self.assets[1] or self.ribbon.get_visible()))

    def replay(self, *_):
        self.refresh()
        if self.button.get_mapped():
            self.play()

    def play(self):
        self.stop()
        began = self.ui.glib.get_monotonic_time()

        def frame(_widget, clock):
            phase = max(0., min(1., (clock.get_frame_time() - began) / (1000 * self.current.duration)))
            self.layer.move(self.badge, *position(self.current.palette[-1], phase))
            self.ribbon.phase = phase
            self.ribbon.queue_draw()
            if phase >= 1:
                self.tick = 0
                return False
            return True

        self.tick = self.window.win.add_tick_callback(frame)
