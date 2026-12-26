# SPDX-License-Identifier: MPL-2.0
"""Open explicit links from the displayed message, never from tool payloads or arbitrary markup."""

from html import escape
import re
from urllib.parse import urlsplit

import local_reading
import public_page

URL = re.compile(r"""(?<![a-z0-9_/:])https://[^\s<>"'`，。！？、；：”’）】》]+""", re.I)


def links(text):
    if "https://" not in text.lower() or not local_reading.visible(text):
        return []
    result = []
    for match in URL.finditer(text):
        value = match[0].rstrip(".,;:!?")
        if len(value) > public_page.MAX_URL:
            continue
        for left, right in (("(", ")"), ("[", "]"), ("{", "}")):
            extra = min(len(value) - len(value.rstrip(right)), value.count(right) - value.count(left))
            if extra > 0:
                value = value[:-extra]
        try:
            address = public_page.url(value)
        except (ValueError, public_page.Failure):
            continue
        result.append((match.start(), match.start() + len(value), address))
        if len(result) == 32:
            break
    return result


def follow(w, ui, label, cid, field, visible, item):
    from task_browser import session
    from task_inspector import owner

    key = owner(w)
    i = w.inspector
    if not key or i.menu or not i.allowed() or not label.get_mapped():
        return
    project, task = key[:2]
    service = session(w.root, key)
    if not service:
        return
    request = i.link_request = object()

    def read():
        value = local_reading.message(w.root, project, task, cid or task, field)
        # A clipped visible prefix is not proof of the destination of the full URL.
        return value.startswith(visible) and item in links(value)

    def finish(ok):
        if (
            i.link_request is not request
            or key != owner(w)
            or not i.allowed()
            or i.menu
            or label.get_root() != w.win
            or not label.get_mapped()
            or label.get_text() != visible
        ):
            return
        i.link_request = None
        if not ok or session(w.root, key) != service:
            w.banner.set_text(ui.tr("Link changed or unavailable.", "链接已变更或无法打开。"))
            return
        if not i.browser:
            i.show(key, "browser", service)
        if i.browser and i.bound == key and i.browser.service == service:
            i.browser.start(item[2])

    w.async_call(read, finish)


def offer(ui, box, options, open_link, current):
    choice = None
    if len(options) > 1:
        title = ui.tr("Choose a link", "选择链接")
        names = [title] + [f"{n} · {urlsplit(link).hostname[:21]}" for n, (_, _, link) in enumerate(options, 1)]
        choice = ui.gtk.DropDown.new_from_strings(names)
        choice.update_property([ui.gtk.AccessibleProperty.LABEL], [title])
        box.append(choice)

    def clicked():
        index = choice.get_selected() - 1 if choice else 0
        if 0 <= index < len(options) and current():
            open_link(options[index])

    button = ui.button(ui.tr("Open link", "打开链接"), clicked, "web-browser")
    if choice:
        button.set_sensitive(False)
        choice.connect(
            "notify::selected", lambda c, *_: button.set_sensitive(0 < c.get_selected() <= len(options))
        )
    box.append(button)


def attach(w, ui, label, cid, field):
    # GTK handles selection, keyboard navigation and hovered links. Give
    # the label only local identifiers. Never delegate to the URI handler.
    targets = {}
    updating = False
    fallback = None
    revision = 0
    rendered = press = click = stationary = None

    # A label is reused for successive tasks. A release can hit a new link
    # at exactly the old coordinates. Never claim the initial press.
    def source():
        return w.generation, (w.snapshot or {}).get("run")

    def hit(x, y):
        return targets and label.get_mapped() and w.win.pick(x, y, ui.gtk.PickFlags.DEFAULT) == label

    def link_at(x, y):
        mods = click.get_current_event_state()
        if label.get_selection_bounds()[0] or mods & ui.gtk.accelerator_get_default_mod_mask():
            return None
        point = w.win.translate_coordinates(label, x, y)
        if not point:
            return None
        dx, dy = label.get_layout_offsets()
        scale = ui.pango.SCALE
        inside, index, _ = label.get_layout().xy_to_index(
            int((point[0] - dx) * scale), int((point[1] - dy) * scale)
        )
        if inside:
            # Pango indexes UTF-8 bytes, links() indexes characters.
            offset = len(label.get_text().encode()[:index].decode())
            for tag, (_, (start, end, _)) in targets.items():
                if start <= offset < end:
                    return tag
        return None

    def pressed(_, count, x, y):
        nonlocal press, stationary
        stationary = None
        press = [revision, source()] if hit(x, y) else None
        # After remapping under a stationary pointer GTK has no hover URI
        # until motion. Bind this real gesture to the displayed glyphs.
        if press and count == 1 and label.get_current_uri() is None:
            tag = link_at(x, y)
            if tag:
                stationary = x, y, tag

    def disarm(*_):
        nonlocal stationary
        stationary = None

    def hidden(*_):
        if press is not None:
            # Even a return to the same task must not resume a held click.
            press.clear()

    def released(gesture=None, count=0, x=None, y=None):
        target = stationary
        finish()
        if not target or count != 1 or press != [revision, source()]:
            return
        if target[:2] != (x, y) or not hit(x, y) or link_at(x, y) != target[2]:
            return
        # Route this release through the label's own action before bubbling.
        # No pointer event is synthesized or retried.
        if gesture.set_state(ui.gtk.EventSequenceState.CLAIMED):
            label.emit("activate-link", target[2])

    def finish(*_):
        disarm()
        if press is None:
            return
        before = press

        def clear():
            nonlocal press
            if press is before:
                press = None
            return False

        # The label activates in the same event, after the capture phase.
        ui.glib.idle_add(clear)

    def refresh(*_):
        nonlocal updating, fallback, revision, rendered, click
        if updating or label.get_use_markup():
            return
        targets.clear()
        text = label.get_text()
        if rendered is not None and rendered != (source(), text):
            revision += 1
            rendered = None
        # Avoid a second markup parse on queued notify signals. In particular
        # GMarkup normalizes CR / CRLF, invalidating code block offsets.
        if text == fallback or "\r" in text:
            return
        fallback = None
        offset = 0
        parts = []
        for item in links(text):
            start, end, _ = item
            tag = f"#link-{revision}-{len(targets) + 1}"
            targets[tag] = (text, item)
            parts.append(escape(text[offset:start]))
            parts.append(
                f'<a href="{tag}" title="{escape(ui.tr("Open link", "打开链接"))}">{escape(text[start:end])}</a>'
            )
            offset = end
        if targets:
            if cid is None and click is None:
                click = ui.gtk.GestureClick(button=1)
                click.set_propagation_phase(ui.gtk.PropagationPhase.CAPTURE)
                click.connect("pressed", pressed)
                click.connect("released", released)
                click.connect("stopped", disarm)
                click.connect("cancel", finish)
                click.connect("unpaired-release", finish)
                # Switching tasks unmaps the reused label before button-up.
                # Keep observing the sequence on the stable window instead.
                w.win.add_controller(click)
                label.connect("unmap", hidden)
            rendered = (source(), text)
            parts.append(escape(text[offset:]))
            updating = True
            try:
                label.set_markup("".join(parts))
                # GMarkup can normalize line endings. Keep the original
                # selectable message in that case, with links in its menu.
                if label.get_text() != text:
                    targets.clear()
                    rendered = None
                    fallback = text
                    label.set_text(text)
            finally:
                updating = False

    def activate(_, tag):
        if press is not None and press != [revision, source()]:
            return True
        disarm()
        link = targets.get(tag)
        if link and link[0] == label.get_text():
            if press is not None:
                press.clear()  # One activation per observed button sequence.
            follow(w, ui, label, cid, field, *link)
        return True

    label.connect("activate-link", activate)
    label.connect("notify::label", refresh)
    refresh()
