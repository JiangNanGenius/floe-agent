<!-- docs-updated: 2026-12-14 -->
# From three sites to a reproducible survey report

[简体中文](FIELD_REPORT.zh-CN.md) · [Download exercise files](https://www.floe-agent.com/docs/field-report.zip) · [Browse the sources](https://github.com/JiangNanGenius/floe-agent/tree/main/docs/examples/field-report) · [Automate the checks](AUTOMATION_LAB.md)

Which readings reach 20? What is the sum of **all** readings in each district? These questions use the same data, but the district totals must include readings below 20. You will deliver a GeoJSON file with statistics, a one-page PDF and an editable paper project.

Use an iPhone or iPad build with Map Editor and LaTeX Paper. Landscape works well. Start with the built-in sample. You can work without a model or personal data. Unzip the exercise in Files. The CSV is an independent cross-check. Open the two SQL files in a text editor to copy the queries.

## 1. Establish the baseline

1. In Space → Files, create a blank project from the Map Editor entry. In the layers panel choose **Open sample**. This button appears only when the layer list is empty. Keep existing work and create a separate practice project.
2. Select Sites, choose Zoom to layer and switch to Table. Check the names and readings below. Only `name` and `value` need to be present. The position of each point determines its district.
3. Switch to Districts and find the West and East polygons. Their `population` field and the Roads layer are unrelated to the readings.

| Site | Value | District | At least 20 |
| --- | ---: | --- | --- |
| A | 12 | West | No |
| B | 21 | East | Yes |
| C | 31 | East | Yes |

![Zoom to a selected layer. The screenshot uses a separate import. Use the table for this exercise.](assets/guide/ipad-map-fit.png)

## 2. Query a threshold

Return to Sites and choose **SQL query**. Replace the default statement. Run one statement at a time. The table named `features` represents the selected vector layer, so switching layers changes the available columns.

```sql
SELECT name, value FROM features WHERE value >= 20 ORDER BY value DESC
```

Expect C 31, then B 21. Change the condition to `value > 31` and expect no rows. The attribute table should still have three rows. **The query leaves the map selection unchanged.** Select features separately to highlight them. A query returning two rows does not restrict a layer export to two features.

For a missing column, try `SELECT * FROM features LIMIT 1`. If you see `population`, switch from Districts to Sites. In your own data, double-quote field names containing spaces. Check missing and nonnumeric readings before converting a text column.

## 3. Aggregate sites by district

Select Districts and choose **Analysis → Spatial join**. Apply these settings.

| Field | Choice | Reason |
| --- | --- | --- |
| Layer | Districts | Each output row should represent one polygon |
| Target layer | Sites | Points supply the readings |
| Relation | Intersects (`intersects`) | Include points inside or on the boundary |
| Aggregate field | `value` | Sum the numeric readings on the target |

Select the **new result layer**. Inspect its table or run this query on it.

```sql
SELECT name, join_count, join_sum, join_mean FROM features ORDER BY name
```

| name | join_count | join_sum | join_mean |
| --- | ---: | ---: | ---: |
| East | 2 | 52 | 26 |
| West | 1 | 12 | 12 |

Check both totals. There are three sites and the sum is 64. The overall mean is 64 ÷ 3 ≈ 21.33. Simply averaging the two means gives 19 because the districts have different site counts.

- **Three output rows** — Check the layer order. Use Districts as the primary layer.
- **Correct count, zero sum** — Check that the target contains `value` and inspect its contents. A point can match geometrically even when its reading is unusable.
- **Double counting with your data** — Look for shared boundaries or overlapping polygons. A point can intersect both. Decide how to assign it and reconcile totals against the original layer.
- **A coverage question** — Select Sites, run Buffer with a distance of 100 metres and inspect the polygons. A buffer intersecting a district answers a different question from counting points within it.

## 4. Deliver reusable map data

Long-press the result layer and choose Export layer. Select GeoJSON, turn off Include all vector layers and name it `districts-r1`. Leave output CRS blank for this example. Apply and share the resulting file.

Import that export as a separate project via Space → Files → … → Import geographic data. Check for two polygons, three statistics fields and a sum of 64. If points and roads appear too, check export scope. To deliver a presentation map as well, set the paper and scale in the layout view, add labels and export the map. Retain GeoJSON for further analysis.

![Share the generated file from the layer export result.](assets/guide/ipad-map-export.png)

## 5. Cross-check with Python and test a bad input

Put `sites.csv` and `check.py` in the same project folder. Open a terminal there. On iOS prepare Linux and Python 3 first. On Android select the task environment. On Mac use an installed Python 3. The script only reads the CSV and uses the standard library.

```sh
pwd
ls
python3 check.py sites.csv
```

The script uses the manually assigned districts in the CSV independently of the GIS result. If the numbers differ, compare district membership site by site.

```text
East 2 52 26.0
West 1 12 12.0
Total 64
```

Copy the CSV to `trial.csv`, remove C and run `python3 check.py trial.csv`. Expect `Missing sites: ['C']`. Restore C and change 31 to 41. East now sums to 62 with a mean of 31. The total is 74.

**Repeat the edit in GIS.** Edit C in the original Sites layer, submit and reopen to check the value. Repeat the spatial join and export the new result as `districts-r2`. Keep both exports and compare the statistics.

## 6. Typeset a one-page report

1. Create a LaTeX Paper in Space → Overview. In Project Files, put the supplied `main.tex` text in the main source. Create `rows.tex` beside it and paste the two supplied rows. If several entry points exist, choose Set as main file on the one containing `\\documentclass`.
2. Keep the R1 numbers first. Choose Typeset and open PDF Preview. Expect a numbered table, East and West rows and a reference to Table 1. If you need offline resources, wait for setup before typesetting.
3. Change `R1` to `R2` in the main file. In `rows.tex`, replace the East row with the line below. Save both and typeset again. Check the revision, sum and mean together. Editing the CSV leaves the TeX source unchanged.

```tex
East & 2 & 62 & 31 \\\\
```

| Symptom | Where to look | How to verify |
| --- | --- | --- |
| Missing rows.tex | First file error in the build history log | Match spelling, case and path relative to the main file. Typeset again. |
| Extra alignment tab | Four columns need three separating `&` characters | Check the two trailing backslashes and that West starts on a new row. |
| Table ?? | Compare `\\ref{tab:sites}` with `\\label{tab:sites}` after the caption | Save and typeset again. Check that the number resolves. |
| Preview still says R1 | Check the main file, last successful build and error log | Look for both R2 and 62 before exporting. |

Choose Export PDF and Export project ZIP separately. Read the PDF externally and check both source files in the archive. Send the ZIP to anyone who needs to change the figures.
