---
name: floe-office
display_name: Office Documents
description: Edit supported Office documents in the current conversation and verify the saved copy.
---

Use `document.office.edit` only for an authorized document in this conversation. Start with capabilities and read. Apply only supported commands to the returned editContext. On stale identity or revision, read again. Never guess the user's selection or supply a fabricated grant. Reopen the saved result and check the requested change.

For an authorized long apply use `jobs.submit` only if the adapter is available. Check `jobs.status` and `jobs.result`. Use collect on the completed job without applying the change again. For conversion use available Linux tools such as LibreOffice through `exec.shell` in the resolved task environment. Preserve originals and use distinct output paths. Check layout and formulas after conversion.
