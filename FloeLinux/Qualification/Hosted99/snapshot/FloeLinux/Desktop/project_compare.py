# SPDX-License-Identifier: MPL-2.0
"""Compare a single paired device's existing grants. No dispatch, pairing or mutation."""
import base64
from collections import Counter
from dataclasses import dataclass
from threading import Event
from time import monotonic

from reading_panel import watch
from schedule_runs import _follow_owner
from store import Reject, Store, check, endpoint, text, uid, verify_root
from task_schedule import ERRORS


def project_codes(projects, grants):
    """Display only. Never use the result as a lookup key."""
    blocked = {uid(g) for g in grants}
    ids = []
    seen = set()
    for raw in projects:
        try:
            value = uid(raw)
        except (Reject, ValueError):
            ids.append(None)
            continue
        check(value not in seen, "conflict")
        seen.add(value)
        ids.append(value if value not in blocked and value != "00000000-0000-0000-0000-000000000000" else None)
    lengths = (8, 13, 18)
    counts = Counter(value[:n] for value in ids if value for n in lengths)
    return tuple(next((value[:n] for n in lengths if counts[value[:n]] == 1), None)
                 if value else None for value in ids)


def _scope(w, store, db, peer):
    db.execute("PRAGMA query_only=ON")
    check(store.config(db)["executor"] is True, "notShared")
    device = store.peer(db, peer)
    rows = tuple(map(tuple, db.execute(
        "SELECT project,grantID,name,root,dev,ino,files,shell FROM grants "
        "WHERE peer=? ORDER BY project LIMIT 513", (peer,))))
    check(len(rows) <= 512, "conflict")
    return _follow_owner(w, store), peer, uid(device["epoch"]), device["remote"], rows


def bind(w, raw):
    store = Store(w.root)
    with store.tx(timeout=0) as db:
        return _scope(w, store, db, endpoint(raw))


def read(w, scope, stop):
    """One complete deviceTask v2 directory, independent of tasks or the local workbench."""
    store = Store(w.root)
    owner, peer, _, remote, rows = scope
    flags, valid = [], []
    with store.tx(timeout=.025) as db:
        check(_scope(w, store, db, peer) == scope)
        # End the read-only reservation before Store.access can wait on a mount.
        # Keep query_only on this connection. Revalidate the full snapshot below.
        db.rollback()
        for row in rows:
            check(not stop.is_set(), "cancelled")
            try:
                grant = store.access(db, peer, row[0], row[1])
            except Reject:
                flags.append(False)
                continue
            check(grant["peer"] == peer and grant["project"] == row[0] and grant["grantID"] == row[1])
            name = text(row[2], 1024)
            check(name.isprintable() and "/" not in name and "\\" not in name)
            flags.append(True)
            valid.append(row)
        check(valid or remote == 1, "notShared")
        check(owner == _follow_owner(w, store) and not stop.is_set())
        db.execute("BEGIN")
        check(_scope(w, store, db, peer) == scope)
    codes = project_codes([row[0] for row in valid], [row[1] for row in valid])
    return tuple(flags), tuple((row[2], code) for row, code in zip(valid, codes))


def current(w, scope, flags, stop=None):
    # Reject late replies, including regrant with the same project ID, and changes
    # to excluded roots which may change the shortest unambiguous prefix.
    try:
        store = Store(w.root)
        with store.tx(timeout=0) as db:
            check(_scope(w, store, db, scope[1]) == scope)
        check(len(flags) == len(scope[-1]))
        # No SQLite reservation while checking the filesystem on a refresh.
        for row, expected in zip(scope[-1], flags):
            check(stop is None or not stop.is_set(), "cancelled")
            try:
                valid = verify_root(row[3]) == row[4:6]
            except (Reject, OSError):
                valid = False
            check(valid == expected)
        with store.tx(timeout=0) as db:
            return _scope(w, store, db, scope[1]) == scope
    except ERRORS:
        return False


def filtered(items, term):
    needle = term.casefold()
    return [(name, code) for name, code in items if needle in name.casefold()]


@dataclass(frozen=True, repr=False)
class Choice:
    peer: str
    epoch: str
    prefix: str
    base32_prefix: str

    def shown(self, size):
        check(size in (52, 64))
        return self.base32_prefix if size == 52 else self.prefix


def choices(records):
    """Only the public IDs and pairing generations already held by this owner."""
    forms = {}
    for peer, epoch in records:
        check(endpoint(peer) == peer and peer not in forms)
        alternate = base64.b32encode(bytes.fromhex(peer)).decode("ascii").lower().rstrip("=")
        check(len(alternate) == 52 and endpoint(alternate) == peer)
        forms[peer] = (uid(epoch), alternate)
    # Compare complete IDs within one spelling only, before paging.
    sizes = range(8, 17)
    counts = Counter((len(value), value[:n]) for peer, (_, alternate) in forms.items()
                     for value in (peer, alternate) for n in sizes)

    def shortest(value):
        return next((value[:n] for n in sizes if counts[len(value), value[:n]] == 1), "")

    return tuple(Choice(peer, epoch, shortest(peer), shortest(alternate))
                 for peer, (epoch, alternate) in forms.items())


def directory(w):
    store = Store(w.root)
    with store.tx(timeout=.025) as db:
        db.execute("PRAGMA query_only=ON")
        check(store.config(db)["executor"] is True)
        owner = _follow_owner(w, store)
        # Do not return pairing material, relay URLs or network addresses to GTK.
        records = db.execute("SELECT id,epoch FROM peers ORDER BY id")
        return owner, choices(records)


def stamp(w):
    # Fast invalidation hint for replies queued on the main loop. No project
    # path, SQL or authorization decision here. Recheck all grants off-thread.
    try:
        store = Store(w.root)
        marks = []
        for suffix in ("", "-wal", "-journal"):
            try:
                st = store.path.with_name(store.path.name + suffix).lstat()
            except FileNotFoundError:
                check(bool(suffix))
                marks.append(None)
            else:
                marks.append((st.st_dev, st.st_ino, st.st_ctime_ns, st.st_mtime_ns, st.st_size))
        return _follow_owner(w, store), tuple(marks)
    except ERRORS:
        return None


def selected(w, catalog, choice, stop, size=64):
    check(not stop.is_set() and choice.shown(size) and any(choice is item for item in catalog[1]))
    check(directory(w) == catalog)
    scope = bind(w, choice.peer)
    check(scope[0] == catalog[0] and scope[2] == choice.epoch and not stop.is_set())
    snapshot = verified(w, scope, stop)
    check(not stop.is_set() and directory(w) == catalog)
    return snapshot


def verified(w, scope, stop):
    result = read(w, scope, stop)
    check(current(w, scope, result[0], stop) and not stop.is_set())
    return scope, result


class Pending:
    """An edit, device switch or closed dialog retires the current callback permanently."""
    def __init__(self, w, live, expire, draining):
        self.draining = draining
        self.w, self.live, self.expire = w, live, expire
        self.ticket = self.bound = None
        self.deadline = 0

    def clear(self):
        if self.ticket is not None:
            self.ticket.set()
        self.ticket = self.bound = None

    def valid(self):
        if not self.live():
            self.clear()
            return False
        if self.bound is None or stamp(self.w) != self.bound or (
                self.ticket is not None and monotonic() >= self.deadline):
            self.clear()
            self.expire()
            return False
        return True

    def start(self, work, done, *, fresh=False):
        if not self.live() or self.ticket is not None:
            return
        # Canceled filesystem calls may outlive their dialog. Never queue another
        # scan on this window until its actual completion has reached GTK.
        if getattr(self.w, "_project_probe", None) is not None:
            self.draining()
            return
        if fresh:
            self.bound = stamp(self.w)
        if not self.valid():
            return
        self.w._project_probe = self.ticket = ticket = Event()
        self.deadline = monotonic() + 3

        def finish(reply):
            if self.w._project_probe is not ticket:
                return
            self.w._project_probe = None
            if self.ticket is not ticket or ticket.is_set() or not self.valid():
                return
            self.ticket = None
            done(reply)

        try:
            self.w.async_call(lambda: None if ticket.is_set() else work(ticket), finish)
        except RuntimeError:
            finish(None)


def show(w, ui, parent, source):
    tr = ui.tr
    dialog, col = w.modal(tr("Compare shared projects", "核对授权项目"), parent=parent)
    alive = watch(w, ui, dialog, lambda: parent.get_visible() and source.get_mapped() and dialog.get_visible())
    help_text = tr("Choose the fingerprint shown on your paired device. On iOS, open Pairing and Sharing → "
                   "Pair This Device → This Device’s Fingerprint. On Android, open Device Sync (Beta) → This device when sync is ready.",
                   "按已配对设备显示的指纹选择。iOS 请打开“配对与共享 → 本机配对 → 本机设备指纹”，"
                   "Android 在同步会话开启并就绪后打开“设备同步（Beta）→ 本机”。")
    col.append(ui.label(help_text, "small", True))
    col.append(ui.label(tr("This checks local access only. Refresh the project list on your device to compare codes.",
                           "只核对本机授权。请在对端刷新项目列表后比对项目码。"), "small", True))
    status = ui.label("", "small", True)
    heading = ui.label("", "small", True, visible=False)
    picker = ui.box(True, 8)
    manual = ui.box(True, 8)
    entry = ui.gtk.Entry(placeholder_text=tr("Full fingerprint, not pairing info", "完整设备指纹，请勿输入配对信息"),
                         visibility=False)
    fallback = ui.gtk.Expander(label=tr("Enter full fingerprint", "手动输入完整指纹"), child=manual)
    query = ui.gtk.Entry(placeholder_text=tr("Filter by project name", "按项目名筛选"), visible=False)
    rows = ui.box(True, 10)
    nav = ui.box(spacing=12)
    catalog = scope = result = active_page = None
    page = 0
    composing = False
    expired = tr("Access or the paired device list changed, or could not be verified. Refresh and select again.",
                 "授权或配对列表已变化或无法核实，请刷新后重新选择。")

    def reset(message=""):
        nonlocal scope, catalog, result, page, active_page, composing
        composing = False
        work.clear()
        catalog = scope = result = active_page = None
        heading.set_text("")
        heading.set_visible(False)
        page = 0
        ui.clear(rows)
        ui.clear(picker)
        query.set_visible(False)
        nav.set_visible(False)
        query.set_text("")
        fallback.set_expanded(False)
        fallback.set_visible(False)
        entry.set_text("")
        status.set_text(message)

    def draining():
        reset(tr("A previous check is still ending. Refresh again shortly.",
                 "上次核对仍在结束，请稍后刷新。"))

    work = Pending(w, alive, lambda: reset(expired), draining)

    def draw(index):
        nonlocal page
        if result is None or not work.valid():
            return
        hits = filtered(result[1], query.get_text())
        page = max(0, min(index, (len(hits) - 1) // 12))
        start = page * 12
        ui.clear(rows)
        for name, code in hits[start:start+12]:
            row = ui.box(True, 3)
            row.append(ui.label(name, wrap=True))
            line = (tr("Project code ", "项目码 ") + code if code else
                    tr("Project codes match. Check the projects on your computer.", "项目码无法区分，请核对电脑上的项目。"))
            row.append(ui.label(line, "small", True))
            rows.append(row)
        status.set_text((tr("Local access", "本机授权") + f" · {start+1}–{min(start+12,len(hits))} / {len(hits)}")
                        if hits else tr("No matching projects.", "没有匹配的项目。"))
        query.set_visible(True)
        nav.set_visible(len(hits) > 12)
        previous.set_sensitive(start > 0)
        following.set_sensitive(start + 12 < len(hits))

    def reveal(reply):
        nonlocal scope, result
        if not reply:
            reset(expired)
            return
        scope, result = reply
        draw(0)

    def choose(before, item, token, size):
        nonlocal catalog
        if before is not catalog or token is not active_page or not work.valid() or work.ticket is not None:
            return
        catalog = None
        heading.set_text(prefix_title(item, size))
        heading.set_visible(True)
        ui.clear(picker)
        fallback.set_visible(False)
        entry.set_text("")
        status.set_text(tr("Checking local access…", "正在核对本机授权…"))
        work.start(lambda stop: selected(w, before, item, stop, size), reveal)

    def manual_read():
        if not alive() or composing or not fallback.get_visible() or not fallback.get_expanded():
            return
        try:
            peer = endpoint(entry.get_text())
        except ERRORS:
            status.set_text(tr("Enter the complete device fingerprint.", "请输入完整设备指纹。"))
            return
        if not work.valid() or work.ticket is not None:
            return
        before = work.bound
        reset(tr("Checking local access…", "正在核对本机授权…"))
        work.bound = before
        work.start(lambda stop: verified(w, bind(w, peer), stop), reveal)

    def prefix_title(item, size):
        return tr("Fingerprint starts with ", "指纹开头为 ") + item.shown(size)

    def select_page(before, index, token=None, size=64):
        nonlocal active_page
        if before is not catalog or token is not active_page or not work.valid():
            return
        ui.clear(picker)
        active_page = next_token = object()
        if not before[1]:
            return
        alternate = 52 if size == 64 else 64
        sample, other = ("91c0e8af", "j2p7s4kt") if size == 64 else ("j2p7s4kt", "91c0e8af")
        status.set_text(tr(f"Compare the start of the fingerprint (e.g. {sample}). If unsure, enter it in full.",
                           f"请核对指纹开头（格式示例 {sample}）。不确定时可直接输入完整指纹。"))
        picker.append(ui.button(tr(f"Show the other format (e.g. {other})", f"切换格式（示例 {other}）"),
                                lambda: select_page(before, 0, next_token, alternate)))
        listing = [item for item in before[1] if item.shown(size)]
        for item in listing[index:index+12]:
            picker.append(ui.button(prefix_title(item, size), lambda row=item: choose(before, row, next_token, size)))
        if index:
            picker.append(ui.button(tr("Previous", "上一页"), lambda: select_page(before, index - 12, next_token, size)))
        if len(listing) > index + 12:
            picker.append(ui.button(tr("Next", "下一页"), lambda: select_page(before, index + 12, next_token, size)))
        if len(listing) < len(before[1]):
            status.set_text(tr("Some fingerprints look alike. Enter the full fingerprint for devices not listed.",
                               "部分设备指纹相近。未列出的设备请手动输入完整指纹。"))

    def show_list(reply):
        nonlocal catalog
        fallback.set_visible(True)
        if reply is None:
            status.set_text(tr("Cannot list devices. Check the full fingerprint manually.",
                               "无法列出设备，请手动核对完整指纹。"))
            return
        catalog = reply
        status.set_text(tr("Choose a paired device.", "请选择已配对设备。") if reply[1] else
                        tr("No paired devices.", "暂无已配对设备。"))
        select_page(reply, 0)

    def reload():
        if alive():
            reset(tr("Reading paired devices…", "正在读取已配对设备…"))
            work.start(lambda stop: directory(w), show_list, fresh=True)

    def fence():
        if not alive():
            return False
        if work.bound is not None:
            work.valid()
        return True

    def refresh():
        if not alive():
            return False
        if work.bound is not None and work.valid() and result is not None and work.ticket is None:
            target, flags = scope, result[0]
            work.start(lambda stop: current(w, target, flags, stop),
                       lambda ok: None if ok else reset(expired))
        return True

    def preedit(_, value):
        nonlocal composing
        composing = bool(value)
        fetch.set_sensitive(not composing and bool(entry.get_text()))

    fetch = ui.button(tr("Check local access", "核对本机授权"), manual_read)
    fetch.set_sensitive(False)
    manual.append(entry)
    manual.append(fetch)
    entry.get_delegate().connect("preedit-changed", preedit)
    entry.connect("changed", lambda *_: fetch.set_sensitive(not composing and bool(entry.get_text())))
    entry.connect("activate", lambda *_: manual_read())
    previous = ui.button(tr("Previous", "上一页"), lambda: draw(page - 1))
    following = ui.button(tr("Next", "下一页"), lambda: draw(page + 1))
    nav.append(previous)
    nav.append(following)
    nav.set_visible(False)
    for item in (ui.button(tr("Refresh devices", "刷新设备列表"), reload), heading, status, picker, fallback, query, nav, rows):
        col.append(item)
    dialog.connect("unrealize", lambda *_: reset())
    query.connect("changed", lambda *_: draw(0))
    ui.glib.timeout_add(120, fence)
    ui.glib.timeout_add(1200, refresh)
    reload()
