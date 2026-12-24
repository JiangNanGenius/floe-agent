# SPDX-License-Identifier: MPL-2.0
"""Local GTK theme inventory and calendar. Persist stable keys, never atlas slots."""

from dataclasses import dataclass
from functools import lru_cache
import hashlib
import theme_ambient as ambient
from pathlib import Path


@dataclass(frozen=True)
class Theme:
    key: str
    zh: str
    en: str
    palette: tuple
    slot: int | None = None
    seasonal: bool = False
    artwork: bytes | None = None

    author: str = ""
    badge: bytes | None = None
    texture: bytes | None = None
    wash: int = 6
    surface: str = "soft"
    corners: str = "round"
    duration: int = 1600
    interaction: str = "none"
    layers: tuple = ()
    ambient: str = "none"
    density: int = 2
    speed: int = 100
    wind: int = 15

    def label(self, ui):
        return ui.tr(self.en, self.zh)


FLOE = Theme("floe", "Floe 原貌", "Floe", ("1768DA", "77B1FF", "3478EE", "91C9FF", "none"))


def resources():
    here = Path(__file__).resolve().parent
    bundled = here / "FloeHolidays"
    if not bundled.exists() and (here.parent / "Scripts/stage-workbench.sh").is_file():
        return here.parents[1] / "FloeHolidays"
    return bundled


def read_asset(folder, name, digest):
    with (folder / name).open("rb") as src:
        data = src.read(4 * 1024 * 1024)
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("invalid theme asset")
    return data


@lru_cache(maxsize=1)
def calendar(folder):
    def table(name, digest):
        rows = read_asset(folder, name, digest).decode("ascii").splitlines()
        return {key: int(index) for key, index in (row.split(",") for row in rows)}

    dates = table("dates.csv", "b8d234270e1afcbbb234e3b34195ec9a67df9d438f942b2f84e75ea7e6955acf")
    fixed = table("fixed.csv", "f8b76a86ccb9a7a468d36c6333c4063e5e3e92fe688d096e34574c78154dcc84")
    return dates, fixed


def lookup(day, folder):
    dates, fixed = calendar(folder)
    return dates.get(day) if "2025" <= day[:4] <= "2050" else fixed.get(day[4:])


@lru_cache(maxsize=1)
def builtins(folder):
    raw = read_asset(folder, "colors.csv", "e3f077f0e4890e331f98b1ecc8de98ba16a0ddd807ed96a159e6fca57525e06a")
    result = {}
    for line in raw.decode().splitlines():
        slot, key, light, dark, primary, secondary, motion, zh, en = line.split(",")
        i = int(slot)
        result[i] = Theme(key, zh, en, (light, dark, primary, secondary, motion), i, i < 25,
                          interaction="glow", duration={3: 1900, 15: 2250, 21: 2100}.get(i, 1850),
                          ambient=ambient.SEASONS[i] if i < 25 else "none")
    return result


def inventory(packages):
    daily = {FLOE.key: FLOE}
    try:
        daily.update((t.key, t) for t in builtins(resources()).values() if not t.seasonal)
    except (OSError, ValueError):
        pass
    for key, raw in packages.items():
        try:
            theme = imported(raw)
            if theme.key == key:
                daily[key] = theme
        except (RecursionError, ValueError, TypeError, OSError):
            continue
    return daily


@lru_cache(maxsize=12)
def imported(raw):
    import theme_pack
    return theme_pack.parse(raw.encode("utf-8"))


def holiday(day):
    try:
        slot = lookup(day, resources())
        if slot is not None:
            return builtins(resources())[slot]
    except (KeyError, OSError, ValueError):
        pass
    return None


def resolve(packages, key, automatic, day):
    daily = inventory(packages).get(key, FLOE)
    return daily, (holiday(day) if automatic else None) or daily


def change(root, previous, day, key, *, raw=None, remove=False):
    """Compare the previewed revision before replacing an imported package."""
    import desktop_preferences as prefs
    from store import check

    def commit(state):
        check(all(state[k] == previous[k] for k in ("daily", "enabled", "packages")), "conflict")
        packages = state["packages"]
        if remove:
            check(key.startswith("user:") and key in packages)
            del packages[key]
            if state["daily"] == key:
                state["daily"] = FLOE.key
            return
        if raw is not None:
            check(key.startswith("user:") and imported(raw).key == key)
            packages[key] = raw
        check(key in inventory(packages))
        state["daily"] = key
        if state["enabled"] and holiday(day):
            state["enabled"] = False

    return prefs.themes(root, update=commit)[0]
