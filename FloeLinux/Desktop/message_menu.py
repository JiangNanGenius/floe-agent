# SPDX-License-Identifier: MPL-2.0
"""Message-specific GTK actions. Capture identity on opening, validate again on activation."""

import local_reading


def menu(ui, target, actions, name):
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

    def opened(*_):
        nonlocal action, point
        action, enabled, existing = actions(point)
        point = None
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


def message(ui, label, field, actions):
    prompt = field == "prompt"
    name = ui.tr("Message actions", "消息操作") if prompt else ui.tr("Answer actions", "回答操作")
    row = ui.box(spacing=4)
    control = menu(ui, label, actions, name)
    if prompt:
        row.set_halign(ui.gtk.Align.END)
        row.append(control)
    row.append(label)
    if not prompt:
        row.append(control)
    return row


def regular(w, ui, label, field, cid=None):
    def actions(_point):
        if not w.snapshot or w.page != "task":
            return None, False, False
        project, task, generation = w.project, w.task, w.generation
        source = cid or task
        visible = label.get_text()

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
                and (
                    (field == "prompt" and not cid and w.snapshot.get("canStop"))
                    or (w.snapshot.get("follow") and (cid or not w.snapshot.get("notice")))
                )
            )

        def apply(reuse):
            if not active():
                return

            def finish(value):
                if not active():
                    return
                if not value or not value.startswith(visible):
                    w.banner.set_text(ui.tr("Message changed or unavailable.", "消息已变更或无法读取。"))
                elif reuse:
                    if can_add():
                        w.reuse(value)
                else:
                    w.win.get_clipboard().set(visible)

            w.async_call(lambda: local_reading.message(w.root, project, task, source, field), finish)

        return apply, can_add(), bool(w.contents())

    return message(ui, label, field, actions)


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
