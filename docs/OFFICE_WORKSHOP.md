<!-- docs-updated: 2026-12-14 -->
# Office · Reconcile a budget and deliver three editable files

[简体中文](OFFICE_WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [All workshops](WORKSHOP.md)

A workshop grows from 20 to 24 people. Deliver a recalculating XLSX, a Word change note and two presentation slides. All amounts are fictional and use the same unit. Keep the original and make a working copy named `Budget-R2.xlsx`.

## 1. Trace the total back to inputs

Import a copy of `office-native-real-budget.xlsx` in Space → Files. Open Budget. Check D8 for `=SUM(D3:D7)`. Inspect the references in D4 and D5. If only the result is visible, enter cell editing, verify the leading equals sign and exit.

| Row | A Item | B Quantity | C Unit price | D Formula | Original amount |
| --- | --- | ---: | ---: | --- | ---: |
| 3 | Venue | 1 | 600 | `=B3*C3` | 600 |
| 4 | Materials | 20 | 15 | `=B4*C4` | 300 |
| 5 | Refreshments | 20 | 12.5 | `=B5*C5` | 250 |
| 6 | Supplies | 1 | 200 | `=B6*C6` | 200 |
| 7 | Reserve | 1 | 150 | `=B7*C7` | 150 |

Expect 1,500. The source workbook contains formulas without precalculated results. If a preview is blank, inspect the formulas in the editable sheet first. Leave the D8 formula intact.

## 2. Change attendance in two steps

Change only B4 from 20 to 24 and commit. D4 should be 360, D5 should still be 250 and D8 should be 1,560. This intermediate result explains the suspicious figure in `review.txt`.

Now change B5 to 24. Expect D5 to become 300 and D8 to become 1,610. Cross-check independently. Fixed costs total 950 and each person costs 27.5. The new total is 950 + 24 × 27.5 = 1,610. Four extra people add 110, split between 60 for materials and 50 for refreshments.

Temporarily change B5 to 25. Expect 1,622.5. Restore 24, save, close and reopen. Confirm both quantities are 24 and D8 still contains a formula. For a frozen total, check the active sheet, numbers stored as text and formulas replaced with values.

### Constrain the document assistant

Where the document assistant is available, specify `Budget!A2:D8`. Ask for a list of proposed edits first.

> Update only material and refreshment quantities for 24 attendees. Preserve prices, other quantities and formulas. List cell addresses and old and new values. Reconcile the total using fixed and per-person costs. If both quantities are already 24, verify without editing.

Stop if the assistant proposes replacing column D. Check the target is the working copy before applying.

## 3. Detect an outdated cached result

In `calc-stale.xlsx` and `calc-recalculated.xlsx`, A1:A3 contain 1, 2 and 3. Both B1 formulas read `=SUM(A1:A3)`. The first file stores a cached 5 and the second a 6. An editor that recalculates on open may immediately show 6 in both.

1. Calculate 1 + 2 + 3 independently and inspect both formulas.
2. On a copy change A3 to 4. B1 should become 7. Restore 3, save and reopen for 6.
3. If the editor shows 6 but the preview or PDF shows 5, check the filename and revision and refresh the preview. If saving an unverified result is refused, keep the original and recalculate a copy in a compatible editor. Never treat a stale cache as input.

## 4. Document the change in Word

Create a text document in Space → Files → + → Document. Use a heading style for “Workshop attendance · R2”. Open with the change from 20 to 24 people, the total and the reason. Insert a three-column table for item, previous amount and revised amount. Give materials and refreshments one row each, followed by the overall total. Note the unchanged 950 outside the table.

Cite `Budget-R2.xlsx · Budget!A2:D8`. For review, add a comment asking whether 24 servings are confirmed. Include the figures in editable text. Save the DOCX and reopen to check the table, comments and amounts. Reconcile copied figures again whenever the workbook changes.

## 5. Deliver slides and a PDF

Create a presentation. Lead with “24 people, total 1,610, increase 110”. Duplicate the slide and replace its content with the breakdown of +60 and +50 and unchanged fixed costs. Check slide order and remove duplicated conclusions.

Back in Excel, choose PDF under export formats. Select Budget and the range A1:D8. If settings have changed, update the preview. Check the amount column, final row and page count before saving.

![Refresh the PDF preview after adjusting the worksheet print range.](assets/guide/ipad-excel-pdf-refresh.png)

Open the workbook, note, slides and PDF together. Locate 1,610 and 24 in each. A lingering 1,560 points back to the intermediate revision in section 2. Keep XLSX, DOCX and PPTX editable alongside the reading copy. Manually copied figures need a fresh check after each revision.
