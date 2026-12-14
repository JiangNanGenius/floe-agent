<!-- docs-updated: 2026-12-14 -->
# Five advanced workshops · Plan an event

[简体中文](WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [Documentation](README.md)

Two requirements have changed. A sign grows from 60 mm to 80 mm wide and attendance rises from 20 to 24. Revise the design, reconcile costs, edit a short demonstration and make a flawed handoff easy to audit.

These guides follow the iPhone and iPad interface. Each exercise stands alone. Extract the package twice as `Original` and `Working`. Edit only Working. The final exercise needs the unmodified inputs.

## Choose a problem

| Problem | Workshop | What to check |
| --- | --- | --- |
| A dimension changes but the model stays put | [Parametric CAD](CAD_WORKSHOP.md) | Binding, extrusion history, volume, undo and reopening |
| The budget misses a change in attendance | [Office delivery](OFFICE_WORKSHOP.md) | Both quantities, formula caches, Word and slide revisions |
| Sound, captions and picture disagree | [Video editing](MEDIA_WORKSHOP.md) | Frame boundaries, local keyframes, caption offsets and independent audio |
| A command ran in the wrong folder | [Remote development](REMOTE_WORKSHOP.md) | SSH destination, directory, checksums and exit status |
| Two reviews disagree | [Multi-agent review](AGENT_WORKSHOP.md) | Child evidence, unfinished checks and the final report |

## Inside the download

- `brief.txt` contains requirements. `review.txt` deliberately contains two errors. Try the first two sections of the multi-agent exercise before looking up the answers.
- `office-native-real-budget.xlsx` is a fictional event budget. The two `calc-*.xlsx` files illustrate different cached results for the same formula.
- `cuts.mp4` is silent, `tones.m4a` contains three test tones and `cues.srt` contains separate captions.
- `verify.py` and `SHA256SUMS` check for changes in the original inputs. Review the script before running it. Only the remote exercise requires your own host.

## Keep a useful revision record

Record the original, change location, expected outcome and reopened result. For example, “Changed Budget!B5 from 20 to 24. After reopening, D8 still contains a formula and totals 1,610.” Record predicted values, application readings and exported results separately so you can locate a mismatch.

Continue with the [survey report](FIELD_REPORT.md) or [automation and MCP](AUTOMATION_LAB.md). Those use a separate dataset.
