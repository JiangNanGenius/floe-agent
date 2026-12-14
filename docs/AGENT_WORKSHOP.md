<!-- docs-updated: 2026-12-14 -->
# Multi-agent review · Audit a deliberately flawed draft

[简体中文](AGENT_WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [All workshops](WORKSHOP.md)

The workshop includes requirements in `brief.txt` and a deliberately flawed `review.txt`. Withhold the answers until after the first pass. Two subagents collect independent evidence. The parent reconciles differences and writes one report. Use a regular Agent task with tool and delegation support. Provider calls may incur charges.

## 1. Divide independent checks

Extract the package into a dedicated project and select it in the task. Locate both text files, the workbook, MP4 and SRT. Leave the originals untouched.

| Owner | Allowed sources | Return | Avoid |
| --- | --- | --- | --- |
| Budget reviewer | brief.txt and the budget workbook | Cells, formulas, original amounts and revised calculation | Editing or reading the draft's conclusions |
| Video reviewer | brief.txt, cuts.mp4 and cues.srt | Rate, cuts, caption times and observation method | Editing or guessing unseen frames |
| Parent | Both results, brief.txt and review.txt | Volume, discrepancies and evidence gaps | Overwriting the draft |

Sessions can share a workspace. Separate output and cancellation do not create separate copies of files. Give both reviewers read-only assignments and reserve writing for the parent.

## 2. Collect evidence first

Send this to the parent without asking it to write a file yet.

> Run two independent subagents in parallel in this project. A may read only brief.txt and office-native-real-budget.xlsx. Recalculate for the requested attendance and cite sheet, cells, formulas and arithmetic. B may read only brief.txt, cuts.mp4 and cues.srt. Find the zero-based first frame of section three and the first C caption time. Separate measurements from predictions. Neither may read review.txt, edit files or install software. Calculate the sign volume yourself. After both results arrive, read review.txt and give each draft value, checked value, evidence and correction. State unavailable tools or delegation explicitly and list anything unverified.

### Verify that delegation occurred

Open View subagents on the delegation card or Subtasks in the task inspector. Look for two distinct assignments. Open each detail and expand tool requests, results and final replies. Check filenames and ranges. Two paragraphs labelled A and B with no child records count as one answer.

Availability depends on the model, permissions and environment. If parallel delegation is unavailable, perform two read-only passes sequentially and identify them as such. Keep existing access limits.

## 3. Check the results

| Draft claim | Independent check | Expected finding |
| --- | --- | --- |
| Sign volume 4,800 mm³ | 80 × 20 × 3 in brief.txt | Correct arithmetic. No CAD file was supplied for direct measurement |
| Budget 1,560 for 24 | Recalculate Budget rows 4 and 5 for 24 | Correct to 1,610. Only materials changed in the intermediate result |
| Video duration 12 seconds | 360 frames ÷ 30 fps | 12 seconds. Claim direct verification only after reading the media |
| Section three starts on frame 239 | Second 8 × 30 fps, counting from zero | Correct to 240. Frame 239 ends section two |

**Picture and caption start at different times.** C in `cues.srt` starts at 8.5 seconds, 15 frames after the cut. A caption alone cannot establish a purple frame at 255. Ask whether the reviewer inspected frames 239 and 240.

Resolve disagreement by checking revisions and evidence. A result of 1,500 describes the original 20-person workbook accurately but misses the requested attendance of 24.

## 4. Handle waiting, interruption and cancellation

| State | Action |
| --- | --- |
| Running | Check recent results and open questions. Follow any existing long job |
| Ended with partial findings | Inspect the final reply. Request only the missing evidence |
| Interrupted and resumable | Keep the parent running and continue from child details. Return to the parent first if needed |
| Previous result unknown | Inspect the original directory and action record before repeating any write |
| Execution allowance spent | Preserve completed checks and narrow the remainder. The parent can finish outstanding work |
| One check must stop | Cancel the eligible background subagent, confirm and wait for the state change. Cancelled children cannot resume in place |

Keep the shared Linux environment running for other users. Subagents inherit the parent's effective permissions. Role names confer no additional access. Subagents cannot delegate another level.

## 5. Have one task write the report

Once the discrepancies are understood, send the second instruction.

> Only the parent should create workshop-review-r2.md in the project. Report a filename collision first. Keep the draft and sample files intact. Cover all four claims with requirements, draft values, checked results, evidence locations and open checks. Label direct measurements, source text and calculations separately. Do not send anything externally.

Reopen the result. Trace at least one cell reference, one subtitle time and one frame number. Run `python3 verify.py` to confirm the original inputs are intact. This checks listed files only. Review the new report separately.

For your own project, replace the filenames, allowed scope and acceptance criteria together. If two reviewers must change one file, have one propose edits and the other apply them to the latest revision. Verify that saved revision.
