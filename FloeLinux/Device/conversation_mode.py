# SPDX-License-Identifier: MPL-2.0
"""Immutable modes for the native workbench. Authorization still comes from Store."""

from store import check, digest, encode

MODES = ("agent", "chat", "plan")
READ_TOOLS = {
    "chat": frozenset(("files.read", "user.question")),
    "plan": frozenset(("files.read", "files.list", "user.question", "plan.submit")),
}


def validate(value):
    check(type(value) is str and value in MODES)
    return value


def mode(task):
    # Only records written before mode support have an implicit Agent mode.
    value = validate(task.get("taskMode", "agent"))
    if value != "agent":
        check(
            task.get("localOnly") is True
            and task.get("grantPeer") == "workbench"
            and (
                task.get("peer") == "workbench" and task.get("workbench") is True
                or task.get("peer") == "local" and not task.get("workbench") and task.get("source")
            ),
            "notShared",
        )
    return value


def inherited(task, request):
    value = mode(task)
    check(request.get("taskMode", value) == value, "conflict")
    return value


def fingerprint(payload, value):
    # Keep historical Agent operation IDs replayable. Never change their scope.
    return digest(encode(payload if value == "agent" else ["taskMode", validate(value), payload]))


def instruction(value):
    if value == "chat":
        return " Chat only. Answer directly. Never write, execute commands or claim side effects."
    if value == "plan":
        return (
            " Investigate read-only. Submit a concrete proposal with steps and verification via plan.submit "
            "once before finishing. Summarize it briefly. Do not execute the plan or change files."
        )
    return ""
