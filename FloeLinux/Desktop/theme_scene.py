# SPDX-License-Identifier: MPL-2.0
"""Small non-interactive GTK snapshot. No drawing over messages or documents."""

from functools import lru_cache
import math

import theme_catalog as catalog


def pixbuf(data, kind="png"):
    from gi.repository import GdkPixbuf
    loader = GdkPixbuf.PixbufLoader.new_with_type(kind)
    loader.write(data)
    loader.close()
    return loader.get_pixbuf()


@lru_cache(maxsize=2)
def atlas(name):
    digest = {
        "ornaments.png": "f9e97cbe66b51c71e9aeecf0775a07411315f1b746bfc47a072084337910f8cc",
        "ribbons.png": "999f107c14729a9bae803dcc9c1138e8db3bae98972900c1f6447475cc5c2d32",
    }
    return pixbuf(catalog.read_asset(catalog.resources(), name, digest[name]))


def images(gdk, theme):
    if theme.slot is None:
        return tuple(gdk.Texture.new_for_pixbuf(pixbuf(raw)) if raw else None
                     for raw in (theme.artwork, theme.badge, theme.texture))
    i = theme.slot
    banner = atlas("ribbons.png").new_subpixbuf(0, i * 72, 480, 72)
    badge = atlas("ornaments.png").new_subpixbuf(i % 5 * 128, i // 5 * 128, 128, 128) if theme.seasonal else None
    return gdk.Texture.new_for_pixbuf(banner), gdk.Texture.new_for_pixbuf(badge) if badge else None, None


_SHAPES = {
    "spark": '<path d="M32 0 Q34 29 64 32 Q34 35 32 64 Q29 35 0 32 Q29 29 32 0"/>',
    "snow": '<circle cx="32" cy="32" r="21"/><circle cx="32" cy="32" r="30" opacity=".26"/>',
    "glow": '<circle cx="32" cy="32" r="32" fill="url(#light)"/>',
    "cloud": '<path d="M1 36Q0 29 13 30C14 20 30 20 32 28Q42 25 45 32Q66 31 63 36Q34 42 1 36Z" opacity=".85"/>',
    "heart": '<path d="M32 56C-32 11 23-6 32 21C41-6 96 11 32 56Z"/>',
    "petal": '<path d="M8 53Q6 6 53 9Q57 54 8 53Z"/>',
    "crystal": '<g stroke="currentColor" stroke-width="2.7" fill="none" stroke-linecap="round">'
               + ''.join(f'<path transform="rotate({i*60} 32 32)" d="M32 32V3M25 9L32 16L39 9M26 19L32 25L38 19"/>'
                         for i in range(6)) + '</g>',
    "paper": '<rect x="19" y="7" width="26" height="50" rx="4"/>',
    "leaf": '<path d="M6 55Q5 9 57 8Q55 59 6 55"/><path stroke="white" stroke-width="2" d="M6 55L46 21"/>',
    "wave": '<path d="M0 35Q8 26 17 33T34 33T51 33L64 31Q52 43 43 36T26 36T9 36Z"/>',
}


@lru_cache(maxsize=96)
def sprite(gdk, kind, color):
    # Only checked RGB values and built-in shapes. Never parse user-supplied SVG.
    source = f'''<svg xmlns="http://www.w3.org/2000/svg" width="96" height="96" viewBox="0 0 64 64">
    <defs><radialGradient id="light">
      <stop stop-color="#fffbea"/><stop offset=".32" stop-color="{color}" stop-opacity=".92"/>
      <stop offset="1" stop-color="{color}" stop-opacity="0"/>
    </radialGradient></defs><g color="{color}" fill="{color}">{_SHAPES[kind]}</g></svg>'''
    return gdk.Texture.new_for_pixbuf(pixbuf(source.encode(), "svg"))


def layers(theme):
    if not theme.seasonal or theme.palette[-1] == "none":
        return theme.layers
    gold, warm, frost = "#FFE598", "#FFAD43", "#E6FAFF"
    if theme.key in ("lunar_eve", "spring_festival", "lantern"):
        return (("glow", 86, 34, 3, 0, 43, 0, warm), ("glow", 37, 41, -2, 0, 32, 14, warm),
                ("spark", 129, 39, 0, -3, 18, 23, gold), ("spark", 147, 37, 0, -6, 12, 33, gold),
                ("spark", 331, 40, 0, -2, 14, 40, gold), ("glow", 368, 44, 1, 0, 22, 47, gold),
                ("spark", 445, 35, 0, -2, 15, 58, gold))
    if theme.key == "christmas_eve":
        points = ((97, 41), (120, 42), (143, 34), (342, 30), (363, 38), (392, 44), (422, 38), (456, 23))
        return (("glow", 50, 49, 2, 0, 20, 0, gold), ("glow", 76, 48, -2, 0, 20, 6, gold),
                ("spark", 375, 18, 0, -2, 16, 51, gold)) + tuple(
            ("glow", x, y, 0, 0, 27, 8 + i * 8, gold if i % 2 else warm) for i, (x, y) in enumerate(points))
    if theme.key == "mid_autumn":
        return (("glow", 48, 40, 6, -5, 58, 0, gold), ("cloud", 24, 43, 69, -8, 50, 3, frost),
                ("spark", 126, 16, 0, -3, 17, 18, gold), ("spark", 153, 30, 1, -3, 14, 28, gold),
                ("spark", 329, 40, -2, -2, 16, 31, gold), ("petal", 419, 22, -24, 30, 10, 43, warm))
    if theme.key == "dragon_boat":
        kind = "wave"
    elif theme.key in ("winter_solstice", "christmas", "laba"):
        kind = "snow"
    elif theme.key in ("valentine", "qixi", "mothers_day"):
        kind = "heart"
    elif theme.key in ("womens_day", "teachers_day", "double_ninth", "easter"):
        kind = "petal"
    else:
        kind = "spark"
    dx, dy, size = {"wave": (36, -6, 45), "snow": (-11, 31, 8), "heart": (8, -28, 16),
                    "petal": (15, 27, 10), "spark": (2, -16, 17)}[kind]
    color = frost if kind in ("snow", "wave") else "#" + theme.palette[2]
    return tuple((kind, x, 52 if dy < 0 else 13, dx, dy, size - i % 4, i * 10,
                  color if i % 2 else (frost if kind == "snow" else gold))
                 for i, x in enumerate((30, 391, 105, 356, 66, 423)))


def samples(items, phase):
    for kind, x, y, dx, dy, size, delay, color in items:
        t = (phase * 100 - delay) / (100 - delay)
        if 0 < t < 1:
            progress = t * t * (3 - 2 * t)
            yield kind, x + progress * dx, y + progress * dy, size, color, math.sin(math.pi * t) ** 2


@lru_cache(maxsize=1)
def widget_class():
    import gi
    gi.require_version("Graphene", "1.0")
    from gi.repository import Graphene, Gdk, Gtk

    def rect(x, y, width, height):
        r = Graphene.Rect()
        r.init(x, y, width, height)
        return r

    class Ribbon(Gtk.Widget):
        def __init__(self):
            super().__init__(visible=False, can_target=False, focusable=False,
                             accessible_role=Gtk.AccessibleRole.PRESENTATION, valign=Gtk.Align.CENTER)
            self.phase = 1.
            self.spread = False

        def configure(self, theme, assets):
            self.phase = 1.
            self.theme = theme
            self.art, _, self.grain = assets
            self.items = layers(theme)
            self.set_visible(bool(self.art or self.grain or self.items))
            self.queue_draw()

        def do_measure(self, orientation, for_size):
            return (0, 240, -1, -1) if orientation == Gtk.Orientation.HORIZONTAL else (36, 36, -1, -1)

        def do_snapshot(self, snapshot):
            width, height = self.get_width(), self.get_height()
            scale = min(width / 480, height / 72)
            if scale <= 0:
                return
            left, top = (width - 480 * scale) / 2, (height - 72 * scale) / 2
            spread = self.spread and self.theme.seasonal and width > 480 * scale
            gap = (width - 480 * scale) * .76 if spread else 0.
            left -= gap / 2
            area = rect(left, top, 480 * scale + gap, 72 * scale)
            snapshot.push_clip(area)
            if self.grain:
                snapshot.push_opacity(.10)
                for x in (0, 256):
                    snapshot.append_texture(self.grain, rect(left + x * scale, top, 256 * scale, 256 * scale))
                snapshot.pop()
            if self.art:
                motion = self.theme.palette[-1]
                # Only the user illustration can drift. The built-in vignette stays registered to its lights.
                drift = self.theme.artwork and self.phase < 1 and motion != "none"
                a = math.sin(self.phase * math.pi) if drift else 0
                if drift:
                    snapshot.push_opacity(1 - .14 * a if motion == "pulse" else 1.)
                offset_x = 3 * a if motion == "drift" else 0
                offset_y = 1.6 * math.sin(self.phase * math.pi * 2) if drift and motion == "sway" else 0
                if gap:
                    for i in (0, 1):
                        wing = left + i * gap
                        snapshot.push_clip(rect(wing + i * 240 * scale, top, 240 * scale, 72 * scale))
                        snapshot.append_texture(self.art, rect(wing, top, 480 * scale, 72 * scale))
                        snapshot.pop()
                else:
                    snapshot.append_texture(self.art, rect(left + offset_x, top + offset_y, 480 * scale, 72 * scale))
                if drift:
                    snapshot.pop()
            for kind, x, y, size, color, alpha in samples(self.items, self.phase):
                origin = left + (gap if x > 240 else 0)
                if self.theme.seasonal:
                    wing = 315 if x > 240 else 0
                    snapshot.push_clip(rect(origin + wing * scale, top, 165 * scale, 72 * scale))
                snapshot.push_opacity(alpha)
                snapshot.append_texture(sprite(Gdk, kind, color),
                                        rect(origin + (x - size / 2) * scale, top + (y - size / 2) * scale,
                                             size * scale, size * scale))
                snapshot.pop()
                if self.theme.seasonal:
                    snapshot.pop()
            snapshot.pop()

    return Ribbon


def preview(scene, theme, ui, col, dialog):
    settings = ui.gtk.Settings.get_default()
    if theme.palette[-1] == "none" or not settings.get_property("gtk-enable-animations"):
        col.append(scene)
        return
    key = ui.gtk.Button(child=scene, has_frame=False)
    key.update_property([ui.gtk.AccessibleProperty.LABEL], [ui.tr("Replay", "重播")])
    col.append(key)
    tick = None

    def stop(*_):
        nonlocal tick
        if tick:
            scene.remove_tick_callback(tick)
            tick = None
        scene.phase = 1.
        scene.queue_draw()

    def play(*_):
        nonlocal tick
        stop()
        if not settings.get_property("gtk-enable-animations"):
            return
        start = ui.glib.get_monotonic_time()

        def frame(widget, clock):
            nonlocal tick
            if not settings.get_property("gtk-enable-animations") or not dialog.is_active():
                scene.phase = 1.
            else:
                scene.phase = max(0., min(1., (clock.get_frame_time() - start) / (1000 * theme.duration)))
            scene.queue_draw()
            if scene.phase >= 1:
                tick = None
                return False
            return True

        tick = scene.add_tick_callback(frame)

    key.connect("clicked", play)
    scene.connect("unmap", stop)
    play()
