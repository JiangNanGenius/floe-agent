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
    # GTK handles selection, keyboard navigation and link hit testing. Give
    # the label only local identifiers. Never delegate to the URI handler.
    targets = {}
    updating = False
    fallback = None

    def refresh(*_):
        nonlocal updating, fallback
        if updating or label.get_use_markup():
            return
        targets.clear()
        text = label.get_text()
        # Avoid a second markup parse on queued notify signals. In particular
        # GMarkup normalizes CR / CRLF, invalidating code block offsets.
        if text == fallback or "\r" in text:
            return
        fallback = None
        offset = 0
        parts = []
        for item in links(text):
            start, end, _ = item
            tag = f"#link-{len(targets) + 1}"
            targets[tag] = (text, item)
            parts.append(escape(text[offset:start]))
            parts.append(
                f'<a href="{tag}" title="{escape(ui.tr("Open link", "打开链接"))}">{escape(text[start:end])}</a>'
            )
            offset = end
        if targets:
            parts.append(escape(text[offset:]))
            updating = True
            try:
                label.set_markup("".join(parts))
                # GMarkup can normalize line endings. Keep the original
                # selectable message in that case, with links in its menu.
                if label.get_text() != text:
                    targets.clear()
                    fallback = text
                    label.set_text(text)
            finally:
                updating = False

    def activate(_, tag):
        link = targets.get(tag)
        if link and link[0] == label.get_text():
            follow(w, ui, label, cid, field, *link)
        return True

    label.connect("activate-link", activate)
    label.connect("notify::label", refresh)
    refresh()
