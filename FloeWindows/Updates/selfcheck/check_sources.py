#!/usr/bin/env python3
"""Lightweight source checks for Floe.Windows.Updates.

Runs anywhere python3 exists (no .NET/NSIS/pwsh required):
  * XML-parse every .csproj
  * JSON-parse every .json under feed/ and tests fixtures
  * byte-compile every .py under tools/ and the repo-root sign.py
  * NSIS structural sanity (sections, functions, endif balance)
  * C# brace balance + public API presence + no TODO/FIXME/placeholder
  * PowerShell bracket balance

Exits 0 when all checks pass.
"""

import json
import pathlib
import py_compile
import sys
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parent.parent
FAILURES = []


def check(name, fn):
    try:
        fn()
        print(f"PASS  {name}")
    except Exception as exc:  # noqa: BLE001 - report everything
        FAILURES.append(name)
        print(f"FAIL  {name}: {exc}")


def balanced(text, pairs):
    for open_c, close_c in pairs:
        if text.count(open_c) != text.count(close_c):
            raise ValueError(
                f"unbalanced {open_c}{close_c}: "
                f"{text.count(open_c)} vs {text.count(close_c)}")


def csproj_ok():
    files = list(ROOT.rglob("*.csproj"))
    if not files:
        raise ValueError("no .csproj found")
    for path in files:
        ET.parse(path)
        text = path.read_text(encoding="utf-8")
        if "<Nullable>enable</Nullable>" not in text:
            raise ValueError(f"{path.name}: nullable not enabled")
        if "<ImplicitUsings>enable</ImplicitUsings>" not in text:
            raise ValueError(f"{path.name}: implicit usings not enabled")


def json_ok():
    files = list(ROOT.rglob("*.json"))
    for path in files:
        json.loads(path.read_text(encoding="utf-8"))


def python_ok():
    files = [ROOT / "sign.py"] + list((ROOT / "tools").rglob("*.py")) + \
        list((ROOT / "selfcheck").rglob("*.py")) + \
        list((ROOT / "tests").rglob("*.py"))
    for path in files:
        py_compile.compile(str(path), doraise=True)


def nsis_ok():
    nsi = ROOT / "setup" / "FloeAgent.nsi"
    text = nsi.read_text(encoding="utf-8")
    for needle in ("RequestExecutionLevel user", "OutFile",
                   'InstallDir "$LOCALAPPDATA', "WriteUninstaller",
                   'Section "Uninstall"', "mklink /J", "Page directory", "Unicode true",
                   "InstallDirRegKey", "SimpChinese.nlf", "--verify-install"):
        if needle not in text:
            raise ValueError(f"missing {needle!r}")
    if text.count("Section ") < 3:
        raise ValueError("expected main, optional desktop and uninstall sections")
    if text.count("${IF") != text.count("${ENDIF}"):
        raise ValueError("preprocessor if/endif mismatch")
    if 'StrCpy $INSTDIR "$LOCALAPPDATA' in text:
        raise ValueError("installer must preserve the selected directory")
    recursive = [line.strip() for line in text.splitlines() if line.strip().startswith("RMDir /r")]
    if recursive != [r'RMDir /r "${ROOT}\versions"', r'RMDir /r "${ROOT}\updates"']:
        raise ValueError("only owned program and update directories may be retired")
    if text.index("--verify-install") > text.index('!insertmacro Retire "$Previous"'):
        raise ValueError("migration must verify the new installation first")


def csharp_ok():
    files = list((ROOT / "src").rglob("*.cs"))
    if len(files) < 10:
        raise ValueError(f"expected library sources, found {len(files)}")
    api_needles = [
        "public sealed class Updater",
        "public sealed record UpdateOptions",
        "public static class UpdateApplyMode",
        "public static class StartupHealth",
        "Task<string?> CheckAsync(CancellationToken token)",
        "Task InstallAsync(CancellationToken token)",
        "TryHandleApply(string[] args, out int exitCode)",
    ]
    all_text = "\n".join(p.read_text(encoding="utf-8") for p in files)
    for needle in api_needles:
        if needle not in all_text:
            raise ValueError(f"missing API: {needle}")
    for path in files:
        text = path.read_text(encoding="utf-8")
        balanced(text, [("{", "}"), ("(", ")"), ("[", "]")])
        for banned in ("TODO", "FIXME", "HACK", "placeholder", "NotImplemented"):
            if banned in text:
                raise ValueError(f"{path.name}: banned token {banned!r}")


def powershell_ok():
    files = list(ROOT.rglob("*.ps1"))
    if not files:
        raise ValueError("no .ps1 found")
    for path in files:
        text = path.read_text(encoding="utf-8")
        balanced(text, [("{", "}"), ("(", ")")])
        if "python3" in text:
            raise ValueError(f"{path.name}: use 'python', not 'python3'")
        if "[Path]::" in text:
            raise ValueError(f"{path.name}: use [IO.Path]::")


def main():
    check("csproj XML + nullable/implicit usings", csproj_ok)
    check("JSON fixtures parse", json_ok)
    check("python tools compile", python_ok)
    check("NSIS structural sanity", nsis_ok)
    check("C# sources balanced + public API present", csharp_ok)
    check("PowerShell structural sanity", powershell_ok)
    print()
    if FAILURES:
        print("FAILED:", ", ".join(FAILURES))
        return 1
    print("all source checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
