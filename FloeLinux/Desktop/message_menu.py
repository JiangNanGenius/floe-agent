# SPDX-License-Identifier: MPL-2.0
"""Message-specific GTK actions. Capture identity on opening, validate again on activation."""

import re

import local_reading
import message_links


def code_blocks(text):
    """Offsets into the original message, excluding the fences but not body line endings."""
    blocks = []
    start = 0
    fence = None
    for end in re.finditer(r"\r\n?|\n|\Z", text):
        line = text[start : end.start()]
        if fence is None:
            opening = re.fullmatch(r" {0,3}(`{3,}|~{3,})(.*)", line)
            if opening:
                marker, info = opening.groups()
                if marker[0] == "~" or "`" not in info:
                    fence, body = marker, end.end()
                    lang = re.match(r"[a-zA-Z0-9+#._-]{1,18}(?=\s|$)", info.strip())
        else:
            mark = line.rstrip(" \t")
            stripped = mark.lstrip(" ")
            if len(mark) - len(stripped) <= 3 and stripped.startswith(fence) and not stripped.strip(fence[0]):
                if text[body:start].strip():
                    blocks.append((body, start, lang[0] if lang else ""))
                fence = None
        start = end.end()
    return blocks


def menu(ui, target, actions, name, recovery=None, *, excerpt=None):
    gtk, tr = ui.gtk, ui.tr
    trigger = gtk.MenuButton(icon_name="view-more-symbolic", valign=gtk.Align.START, has_frame=False)
    trigger.set_tooltip_text(name)
    trigger.update_property([gtk.AccessibleProperty.LABEL], [name])
    trigger.add_css_class("message-more")
    box = ui.box(True, 2)
    pop = gtk.Popover(child=box, autohide=True, has_arrow=False)
    pop.add_css_class("message-actions")
    trigger.set_popover(pop)
    action = None
    point = None

    def invoke(reuse):
        run = action
        pop.popdown()
        if run:
            run(reuse)

    copy = ui.button(tr("Copy", "复制"), lambda: invoke(False), "edit-copy")
    add = ui.button(tr("Reuse in draft", "复用到草稿"), lambda: invoke(True), "edit-paste")
    box.append(copy)
    box.append(add)
    codes = ui.box(True, 2)
    codes.set_size_request(248, -1)
    box.append(codes)

    def offer_codes(run, blocks):
        def selected():
            if run is not action:
                return
            index = choice.get_selected() - 1 if choice else 0
            if 0 <= index < len(blocks):
                pop.popdown()
                run(False, index)

        choice = None
        button = ui.button(tr("Copy code", "复制代码"), selected, "edit-copy")
        if len(blocks) > 1:
            title = tr("Choose a code block", "选择代码块")
            items = [title]
            for i, (_, _, lang) in enumerate(blocks, 1):
                items.append(tr(f"Block {i}", f"代码块 {i}") + (f" · {lang}" if lang else ""))
            choice = gtk.DropDown.new_from_strings(items)
            choice.update_property([gtk.AccessibleProperty.LABEL], [title])
            button.set_sensitive(False)
            choice.connect(
                "notify::selected", lambda obj, *_: button.set_sensitive(0 < obj.get_selected() < len(items))
            )
            codes.append(choice)
        codes.append(button)

    def opened(*_):
        nonlocal action, point
        action, enabled, existing, *extra = actions(point)
        ui.clear(codes)
        extra_action = recovery() if recovery and action else None
        if extra_action:
            title, icon, invoke_answer = extra_action
            bound = action

            def recover():
                if bound is action and pop.get_visible():
                    pop.popdown()
                    invoke_answer()

            codes.append(ui.button(title, recover, icon))
        if action and extra and extra[0]:
            offer_codes(action, extra[0])
        if action and len(extra) > 1:
            run = action
            options, launch = extra[1]

            def visit(item):
                pop.popdown()
                launch(item)

            message_links.offer(ui, codes, options, visit, lambda: run is action and pop.get_visible())
        codes.set_visible(bool(codes.get_first_child()))
        point = None
        if excerpt:
            title = tr("Copy excerpt", "复制节选") if excerpt() else tr("Copy", "复制")
            copy.get_child().get_last_child().set_text(title)
            copy.update_property([gtk.AccessibleProperty.LABEL], [title])
            copy.set_tooltip_text(title)
        copy.set_sensitive(bool(action))
        title = tr("Append to draft", "追加到草稿") if existing else tr("Reuse in draft", "复用到草稿")
        add.get_child().get_last_child().set_text(title)
        add.update_property([gtk.AccessibleProperty.LABEL], [title])
        add.set_tooltip_text(title)
        add.set_sensitive(bool(enabled and action))

    def closed(*_):
        nonlocal action
        action = None

    pop.connect("show", opened)
    pop.connect("closed", closed)

    def pressed(gesture, n, x, y):
        nonlocal point
        if trigger.is_sensitive() and trigger.is_visible():
            point = (int(x), int(y))
            gesture.set_state(gtk.EventSequenceState.CLAIMED)
            trigger.popup()

    def keyboard(_, key, code, mods):
        if (
            trigger.is_sensitive()
            and trigger.is_visible()
            and (key == ui.gdk.KEY_Menu or (key == ui.gdk.KEY_F10 and mods & ui.gdk.ModifierType.SHIFT_MASK))
        ):
            trigger.popup()
            return True
        return False

    right = gtk.GestureClick(button=3)
    right.connect("pressed", pressed)
    keys = gtk.EventControllerKey()
    keys.connect("key-pressed", keyboard)
    for ctrl in (right, keys):
        ctrl.set_propagation_phase(gtk.PropagationPhase.CAPTURE)
        target.add_controller(ctrl)
    target.set_focusable(True)
    return trigger


def message(ui, label, field, actions, recovery=None, **menu_options):
    prompt = field == "prompt"
    name = ui.tr("Message actions", "消息操作") if prompt else ui.tr("Answer actions", "回答操作")
    row = ui.box(spacing=4)
    control = menu(ui, label, actions, name, recovery, **menu_options)
    if prompt:
        row.set_halign(ui.gtk.Align.END)
        row.append(control)
    row.append(label)
    if not prompt:
        row.append(control)
    return row


def regular(w, ui, label, field, cid=None, **menu_options):
    def actions(_point):
        if not w.snapshot or w.page != "task":
            return None, False, False
        project, task, generation = w.project, w.task, w.generation
        source = cid or task
        visible = label.get_text()
        blocks = code_blocks(visible)
        run = w.snapshot.get("run")

        def active():
            return (
                not w.closed
                and w.page == "task"
                and not w.busy
                and w.snapshot
                and (project, task, generation) == (w.project, w.task, w.generation)
                and label.get_root() == w.win
                and label.is_visible()
                and visible == label.get_text()
            )

        def can_add():
            return bool(
                w.edit
                and w.input.get_editable()
                and not w.composing
                and not w.draft_editor
                and w.snapshot.get("run") == run
                and (
                    (field == "prompt" and not cid and w.snapshot.get("canStop"))
                    or (w.snapshot.get("follow") and (cid or not w.snapshot.get("notice")))
                )
            )

        def apply(reuse, index=None):
            def current():
                return active() and (
                    index is None
                    or (
                        not reuse
                        and 0 <= index < len(blocks)
                        and label.get_mapped()
                        and w.snapshot.get("run") == run
                    )
                )

            if not current() or (reuse and not can_add()):
                return

            def finish(value):
                if not current():
                    return
                # A clipped prior turn might end in a prefix of a longer, invalid closing line.
                if (
                    not value
                    or not value.startswith(visible)
                    or (
                        index is not None
                        and value != visible
                        and (not cid or blocks[index] not in code_blocks(value))
                    )
                ):
                    w.banner.set_text(ui.tr("Message changed or unavailable.", "消息已变更或无法读取。"))
                elif index is not None:
                    start, end, _ = blocks[index]
                    w.win.get_clipboard().set(visible[start:end])
                elif reuse:
                    if can_add():
                        w.reuse(value)
                else:
                    w.win.get_clipboard().set(visible)

            w.async_call(lambda: local_reading.message(w.root, project, task, source, field), finish)

        result = apply, can_add(), bool(w.contents()), blocks
        options = message_links.links(visible)
        if options:

            def launch(item):
                if active() and run == w.snapshot.get("run"):
                    message_links.follow(w, ui, label, cid, field, visible, item)

            return (*result, (options, launch))
        return result

    def focused(widget, *_):
        # GTK may select a focused label and clear the draft via X11 PRIMARY
        # before Shift+F10 opens the menu. Keep the range with its draft.
        if widget.has_focus() and w.page == "task" and w.task:
            w.remember_draft_selection()

    if hasattr(ui, "gtk"):
        label.connect("notify::has-focus", focused)
        message_links.attach(w, ui, label, cid, field)
    def recovery():
        if cid is None and w.snapshot and (field == "prompt") == (not w.snapshot.get("answer")):
            return w.answer_action()

    return message(ui, label, field, actions, recovery, **menu_options)


def private(chat, label, index):
    def ready():
        return (
            not chat.closed
            and chat.w.temp is chat
            and chat.w.page == "temporary"
            and index < len(chat.messages)
            and chat.messages[index]["content"] == label.get_text()
        )

    def editable():
        return not chat.turn and not chat.saving and not chat.composing

    def apply(reuse):
        if not ready():
            return
        text = chat.messages[index]["content"]
        if not reuse:
            chat.w.win.get_clipboard().set(text)
        elif editable():
            draft = chat.contents()
            combined = draft + "\n" + text if draft else text
            if len(combined.encode()) > 16384:
                chat.notice.set_text(chat.tr("Draft too long", "草稿过长"))
                return
            chat.buf.set_text(combined)
            chat.buf.place_cursor(chat.buf.get_end_iter())
            chat.input.grab_focus()

    return message(
        chat.ui,
        label,
        "answer" if index % 2 else "prompt",
        lambda _point: (apply if ready() else None, editable(), bool(chat.contents())),
    )
