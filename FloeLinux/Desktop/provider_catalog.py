# SPDX-License-Identifier: MPL-2.0
"""Local, read-only directory for the GTK workbench. No account discovery or key access."""

import json
import re
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from models import endpoint
from store import Reject

PROTOCOLS = {
    ("openai-chat-completions", "bearer"): ("chat", "OpenAI Chat Completions"),
    ("openai-responses", "bearer"): ("responses", "OpenAI Responses"),
    ("anthropic-messages", "apiKeyHeader"): ("anthropic", "Anthropic Messages"),
}
# Same non-addable providers as ProviderCatalogIndex.hiddenPresetIDs.
RESTRICTED = {"github-copilot", "azure", "amazon-bedrock", "google-vertex"}
LIMIT = 2 * 1024 * 1024


def normalize(value):
    return unicodedata.normalize("NFKC", value).casefold()


def plain(value):
    if not isinstance(value, str) or not value.isprintable() or not value.strip() or len(value.encode()) > 512:
        raise ValueError
    return value.strip()


def strings(values):
    if not isinstance(values, list) or len(values) > 256:
        raise ValueError
    return tuple(plain(value) for value in values)


def unique(items):
    result = dict(items)
    if len(result) != len(items):
        raise ValueError
    return result


# Dedicated endpoints can still list text as both input and output.
# Match whole family tokens only. A general vision or code model remains eligible.
SPECIALIST = re.compile(
    r"(?:^|[-_./:])(?:embed(?:dings?)?|re[-_]?rank(?:er|ing)?|bge|e5|tts|asr|stt|whisper|realtime|"
    r"transcrib(?:e|ing)|transcription|moderation|prompt-guard|safeguard|paddleocr|ocr|(?:chat)?gpt-image|"
    r"image-generation|nano-banana|dall-e|imagen|seedream|seedance|sora)(?:$|[-_./:])",
    re.I,
)


def text_model(name, meta):
    if SPECIALIST.search(name):
        return False
    return "text" in strings(meta.get("input", ["text"])) and strings(meta.get("output", [])) == ("text",)


@dataclass(frozen=True)
class Entry:
    name: str
    keywords: str
    protocol: str
    title: str
    url: str
    candidates: tuple
    other: tuple
    restricted: bool
    aliases: tuple

    def match(self, query):
        terms = [term for term in normalize(query[:128]).split() if term not in self.keywords]
        if not terms:
            return self.candidates, self.other

        def hits(names):
            return tuple(n for n in names if all(term in normalize(n) for term in terms))

        return hits(self.candidates), hits(self.other)

    def selection(self, model):
        if model not in self.candidates:
            raise ValueError
        return self.protocol, self.url, model


def entry(row, hosts):
    identity, name = plain(row["presetID"]), plain(row["name"])
    host = urlsplit(row.get("baseURL") or "").hostname or ""
    # A legacy domain may now belong to a separate regional preset. Keep
    # unclaimed domains searchable without ever making them request URLs.
    legacy = (d for d in strings(row["domains"]) if d.lower() not in hosts)
    aliases = tuple(dict.fromkeys((*strings(row["aliases"]), *legacy)))
    keywords = normalize(" ".join((identity, name, *aliases, host)))
    ids = strings(row["models"])
    restricted = row["availability"] != "available" or identity in RESTRICTED
    protocol, title = PROTOCOLS.get((row["defaultProtocol"], row["authStyle"]), ("", ""))
    url = row.get("baseURL")
    if restricted or not protocol or not url:
        return Entry(name, keywords, "", "", "", (), ids, restricted, aliases)
    # Secondary services (image/video endpoints) never supply a chat URL.
    parsed = urlsplit(endpoint(url))
    if parsed.scheme != "https" or not parsed.hostname.isascii() or not url.isascii() or "%" in parsed.netloc:
        raise ValueError
    metadata = row.get("modelMetadata", {})
    choices, other = [], []
    for model in dict.fromkeys(ids):
        (choices if text_model(model, metadata.get(model, {})) else other).append(model)
    return Entry(name, keywords, protocol, title, url, tuple(choices), tuple(other), False, aliases)


def load(path):
    try:
        with path.open("rb") as stream:
            raw = stream.read(LIMIT + 1)
        if len(raw) > LIMIT:
            return ()
        document = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
        rows = document["providers"]
        if type(document["schemaVersion"]) is not int or document["schemaVersion"] != 1:
            return ()
        if not isinstance(rows, list) or len(rows) > 256 or len({r["presetID"] for r in rows}) != len(rows):
            return ()
        hosts = {urlsplit(row.get("baseURL") or "").hostname for row in rows}
        return tuple(entry(row, hosts) for row in rows)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, Reject):
        return ()


def bundled():
    here = Path(__file__).resolve().parent
    path = here / "ProviderCatalog.json"
    if (here.parent / "Scripts/stage-workbench.sh").is_file():
        path = here.parents[1] / "FloeAgent/FloeApp/Resources/ProviderCatalog.json"
    return load(path)


def browse(window, ui, parent, accept):
    gtk, tr = ui.gtk, ui.tr
    panel = ui.margins(ui.box(True, 10), 16)
    detail, _ = parent.settings_flow.push(tr("Provider catalog", "供应商目录"), panel)
    directory = bundled()
    if not directory:
        panel.append(ui.label(tr("Catalog unavailable. Enter the details manually.", "目录不可用，请手动填写。"), wrap=True))
        return
    previous = None
    selected = None
    bar = ui.box(spacing=6)
    panel.append(bar)
    search = gtk.SearchEntry(hexpand=True)
    title = tr("Search providers or models", "搜索供应商或模型")
    search.set_property("placeholder-text", title)
    search.update_property([gtk.AccessibleProperty.LABEL], [title])
    header = ui.label("", wrap=True)
    panel.append(header)
    rows = ui.box(True, 2)
    view = ui.scroll(rows)
    panel.append(view)
    panel.append(ui.label(tr("Local suggestions only. Review before saving.", "本地候选，核对后再保存。"), "small"))

    restore = ui.history_panel.ScrollRestore(ui, view)

    def row_button(title, activate, *args):
        button = ui.button(title, None, *args)

        def invoke(source):
            # A rebuilt catalog can contain the same provider and model IDs.
            if detail.current() and source.get_parent() is rows:
                activate(source)

        button.connect("clicked", invoke)
        rows.append(button)
        return button

    def back():
        nonlocal selected
        query, offset = previous
        origin, selected = selected, None
        detail.step_back = None
        search.set_text(query)
        target = render(origin=origin)
        if target is None:
            search.grab_focus()
            return True
        target.grab_focus()

        def current():
            return (detail.current() and selected is None and target.get_parent() is rows
                    and parent.get_focus() == target)

        def position():
            point = target.translate_coordinates(rows, 0, 0)
            return point[1] + offset if point else view.get_vadjustment().get_value()

        restore.schedule(view, current, position)
        return True

    def switch(item, source):
        nonlocal selected, previous
        point = source.translate_coordinates(rows, 0, 0)
        previous = search.get_text(), view.get_vadjustment().get_value() - (point[1] if point else 0)
        selected = item
        detail.step_back = back
        render()
        search.grab_focus()

    def choose(item, model):
        if (detail.current() and item is selected
                and model in item.match(search.get_text().strip())[0]):
            detail.close()
            accept(*item.selection(model))

    def render(*_, origin=None):
        restore.cancel()
        target = None
        ui.clear(rows)
        view.get_vadjustment().set_value(0)
        query = search.get_text().strip()
        header.set_visible(selected is not None)
        if selected:
            header.set_text(selected.name + " · " + selected.title + "\n" + selected.url)
            choices, other = selected.match(query)
            for model in choices:
                row_button(model, lambda _, m=model, p=selected: choose(p, m))
            if query:
                for model in other:
                    rows.append(ui.label(tr("Not for chat · ", "非对话候选 · ") + model, "small", True))
        else:
            for item in directory:
                choices, other = item.match(query)
                if choices:
                    option = row_button(item.name, lambda row, p=item: switch(p, row), "go-next")
                    option.get_child().append(ui.label(item.title, "small"))
                    if item is origin:
                        target = option
                elif query and (other or all(t in item.keywords for t in normalize(query).split())):
                    reason = tr("Search only", "仅供检索") if item.restricted else tr("Not for chat", "非对话候选")
                    rows.append(ui.label(item.name + " · " + reason, "small", True))
        if not rows.get_first_child():
            rows.append(ui.label(tr("No matches", "没有匹配项"), "small"))

        return target

    bar.append(search)
    search.connect("changed", render)
    render()
    search.grab_focus()
