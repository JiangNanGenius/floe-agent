---
name: floe-pdf
display_name: PDF Workbench
description: Inspect, split and merge PDFs with available tools in the task Linux environment.
---

Use only available tools in the current task and workspace. Leave the local preview and Notes unchanged. With `exec.shell`, check which PDF utilities are installed, inspect page count, metadata and text, and use available tools such as qpdf or pypdf to split, reorder or combine pages. Request a distinct output path if one already exists. Preserve the originals.

For long work use `jobs.submit` only if it accepts the target. Keep the job ID, check `jobs.status` and `jobs.result`, and use `jobs.cancel` only for an owned job. Reopen the output and compare page order, count and requested changes. Scans may require separately authorized OCR. Report uncertainty in recognized text. A visual mask cannot prove secure deletion. Never claim signature validation or secure redaction from an ordinary edit.
