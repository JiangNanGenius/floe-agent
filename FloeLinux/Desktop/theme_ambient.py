# SPDX-License-Identifier: MPL-2.0
"""Small, deterministic, non-interactive GTK particle field. Units are logical pixels."""

from functools import lru_cache
from math import cos, pi, sin
from random import Random


NAMES = {
    "auto": ("Follow theme", "随主题"), "none": ("Off", "关闭"), "snow": ("Snow", "飘雪"),
    "petals": ("Petals", "花瓣"), "leaves": ("Leaves", "落叶"), "fireflies": ("Fireflies", "流萤"),
    "confetti": ("Confetti", "彩纸"), "fireworks": ("Fireworks", "烟花"),
    "meteors": ("Meteors", "流星"), "hearts": ("Hearts", "爱心"),
}

SEASONS = (
    "fireworks", "snow", "fireworks", "fireworks", "fireflies", "hearts", "petals", "none",
    "petals", "confetti", "petals", "confetti", "confetti", "fireflies", "meteors", "fireflies",
    "fireworks", "leaves", "fireflies", "leaves", "snow", "snow", "snow", "fireworks", "petals",
)


def effect(theme, setting):
    if setting == "none" or theme.slot == 7:
        return "none"
    return theme.ambient if theme.seasonal or setting == "auto" else setting


@lru_cache(maxsize=1)
def seeds():
    rng = Random(5391)
    return tuple(tuple(rng.random() for _ in range(6)) for _ in range(96))


def burst(t, w, h, density, wind, dark):
    # Stagger neighbouring blooms. The bloom coasts outwards as its embers fall.
    for group in range(1 + density):
        cycle, phase = divmod(t + .7 + group * 2.57, 7.8)
        if phase > 2.05:
            continue
        side = (group + int(cycle)) % 2
        x = w * (.135 if side == 0 else .865)
        y = h * (.16 + .13 * ((group + int(cycle)) % 3))
        radius = min(104, w * .16, h * .21)
        u = phase / 2.05
        alpha = min(1, u * 9) * (1 - u ** 1.6) ** 1.15
        yield "glow", x, y, radius * 1.55, "#FFAC48", .42 * alpha, 0
        for i in range(17):
            a = i * 2 * pi / 17 + cycle
            color = ("#FFD878" if dark else "#CE831B") if i % 3 else "#EB6352"
            r = radius * (.68 + .32 * sin(17*i)**2)
            for step in range(4):
                v = max(0, u - .029 * step)
                d = r * (1 - (1 - v)**3)
                px = x + cos(a) * d + wind * v * .15
                py = y + sin(a) * d + radius * .63 * v**2
                yield "spark" if step == 0 and i % 4 == 0 else "snow", px, py, (
                    10 if step == 0 and i % 4 == 0 else 5 - step), color, alpha * (1 - step * .2), 0


def particles(kind, width, height, seconds, density, speed, wind, dark):
    if kind == "none" or min(width, height) <= 0:
        return
    t = seconds * speed / 100
    if kind == "fireworks":
        yield from burst(t, width, height, density, wind, dark)
        kind = "gold"
    count = min(96, int((15 + 14 * density) * max(.72, min(1.68, width * height / 540000))))
    if kind in ("gold", "meteors"):
        count //= 3
    for i, (a, b, c, d, e, f) in enumerate(seeds()[:count]):
        # Two side banks with a thinner, fainter middle.
        edge = a ** 1.23 * .5
        x0 = (edge if i % 2 else 1 - edge) * width
        depth = i % 3
        alpha = (.26 + .14 * depth) * (1 if edge < .26 else .55)
        wave = t * (.55 + c) + b * 2 * pi
        if kind == "meteors":
            elapsed = (t + b * 13) % 13
            if elapsed < 1.35:
                phase = elapsed / 1.35
                for step in range(10):
                    v = phase - step * .021
                    yield ("spark" if not step else "snow", x0 - v * (170 - wind * .4),
                           height * d * .7 + v * 134, 14 if not step else 5 - step * .37,
                           "#B4D9FF" if dark else "#8173C8", sin(pi * phase) * (1 - step / 10) * .8, 0)
            continue
        if kind in ("fireflies", "gold"):
            x = x0 + 32 * sin(wave * .62) + 10 * cos(t + c)
            y = height * e + 42 * cos(wave * .47)
            light = "#FFE383" if dark else "#E59412"
            strength = (.58 + .42 * sin(wave * 1.5)) * alpha
            if kind == "fireflies":
                yield "glow", x, y, 14 + 14 * d, light, strength * .74, 0
            yield "spark" if i % 5 == 0 else "snow", x, y, 3 + 5 * c, light, strength, 0
            continue
        rate = (21 + depth * 23 + f * 14) * (-.62 if kind == "hearts" else 1)
        y = (e * (height + 40) + rate * t) % (height + 40) - 20
        x = (x0 + wind * t * (.15 + depth * .06) + sin(wave) * (7 + 13 * d) + 20) % (width + 40) - 20
        size = 3 + 2 * depth + c * 3
        angle = wave * 24
        if kind == "snow":
            shape = "crystal" if depth == 2 and i % 4 in (1, 2) else "snow"
            color = "#D3ECFF" if dark else "#6893B8"
            if shape == "crystal":
                size = 15 + f * 9
                alpha = min(.78, alpha * 1.47)
            elif i % 7 == 0:
                size *= 2.6
                alpha *= .44
        else:
            shape, colors = {
                "petals": ("petal", ("#E8809E", "#FFAB9C")),
                "leaves": ("leaf", ("#C07830", "#9FAD45")),
                "confetti": ("paper", ("#E16A5B", "#EABB44", "#4DAFB5", "#9874BD")),
                "hearts": ("heart", ("#E6597A", "#EE8C96")),
            }[kind]
            color = colors[i % len(colors)]
            size = 8 + 8 * d
            angle = sin(wave) * 30 if shape == "heart" else wave * 58
        yield shape, x, y, size, color, alpha, angle


@lru_cache(maxsize=1)
def field_class():
    import theme_scene as scene
    import gi
    gi.require_version("Graphene", "1.0")
    from gi.repository import Gdk, Graphene, Gtk

    class Field(Gtk.Widget):
        def __init__(self, owner, window=None):
            super().__init__(can_target=False, focusable=False, accessible_role=Gtk.AccessibleRole.PRESENTATION)
            self.set_overflow(Gtk.Overflow.HIDDEN)
            self.owner, self.window = owner, window
            self.tick = self.elapsed = self.previous = 0
            self.kind, self.theme = "none", None
            self.connect("unmap", self.stop)
            self.connect("map", self.restart)
            self.signals = [(owner, owner.connect("notify::is-active", self.restart))]
            settings = Gtk.Settings.get_default()
            self.signals.append((settings, settings.connect("notify::gtk-enable-animations", self.restart)))
            owner.connect("unrealize", self.close)

        def close(self, *_):
            self.stop()
            for obj, tag in self.signals:
                obj.disconnect(tag)
            self.signals.clear()

        def configure(self, theme, setting):
            kind = effect(theme, setting)
            if self.theme == theme and self.kind == kind:
                return
            self.kind, self.theme = kind, theme
            self.restart()

        def stop(self, *_):
            if self.tick:
                self.remove_tick_callback(self.tick)
                self.tick = 0
                self.queue_draw()

        def restart(self, *_):
            self.stop()
            if (self.get_mapped() and self.owner.is_active() and self.kind != "none"
                    and Gtk.Settings.get_default().get_property("gtk-enable-animations")):
                self.previous = self.elapsed = 0
                self.tick = self.add_tick_callback(self.frame)

        def frame(self, _widget, clock):
            now = clock.get_frame_time()
            if now - self.previous >= 40000:
                if self.previous:
                    self.elapsed += min(.1, (now - self.previous) / 1e6)
                self.previous = now
                self.queue_draw()
            return True

        def reserved(self, width, height):
            w = self.window
            if w is None:
                return []
            if w.page != "task" or not w.body.get_mapped():
                return [(12, 0, width - 12, height)]
            blocks = []
            def block(widget):
                if widget.get_mapped():
                    ok, bounds = widget.compute_bounds(self)
                    if ok:
                        x, y = bounds.get_x(), bounds.get_y()
                        blocks.append((x - 6, y - 6, x + bounds.get_width() + 6, y + bounds.get_height() + 6))
            block(w.inspector.stack)
            item = w.body.get_first_child()
            while item:
                if item == w.feed:
                    message = w.past.get_parent().get_first_child()
                    while message:
                        block(message)
                        message = message.get_next_sibling()
                else:
                    block(item)
                item = item.get_next_sibling()
            return blocks

        def do_snapshot(self, snapshot):
            if not self.tick:
                return
            w, h = self.get_width(), self.get_height()
            dark = Gtk.Settings.get_default().get_property("gtk-application-prefer-dark-theme")
            reserved = self.reserved(w, h)
            theme = self.theme
            for shape, x, y, size, color, opacity, angle in particles(
                    self.kind, w, h, self.elapsed, theme.density, theme.speed, theme.wind, dark):
                r = .58 * size
                # Fade before reaching text or editable controls. A mostly empty
                # transcript need not mask the rest of the viewport.
                for left, top, right, bottom in reserved:
                    gap = max(left - x, x - right, top - y, y - bottom) - r
                    if gap <= 0:
                        opacity = 0
                        break
                    if gap < 22:
                        opacity *= gap / 22
                if opacity < .015:
                    continue
                snapshot.save()
                point = Graphene.Point()
                point.init(x, y)
                snapshot.translate(point)
                if angle:
                    snapshot.rotate(angle)
                snapshot.push_opacity(opacity)
                area = Graphene.Rect()
                area.init(-size/2, -size/2, size, size)
                snapshot.append_texture(scene.sprite(Gdk, shape, color), area)
                snapshot.pop()
                snapshot.restore()

    return Field
