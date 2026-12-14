<!-- docs-updated: 2026-12-14 -->
# Parametric CAD · Change the width and keep the design editable

[简体中文](CAD_WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [All workshops](WORKSHOP.md)

Build a rectangular sign with no holes or fillets. Start at 60 × 20 × 3 mm and change only the width to 80 mm. The final test is whether reverting the variable restores the original shape. Use native 3D design on iPhone or iPad. The supplied `brief.txt` describes revision two.

## 1. Identify the editable original

Create `Sign` in Space → Overview → 3D Design. For a Canvas project, use + → 3D Model and open the resulting node. Keep the native `.floecad` project. An imported STL lacks the sketch and extrusion history needed here.

Face the grid, choose Sketch → Rectangle, select XY and enable touch drawing for finger input. Drag between opposite corners. Look for four edges before drawing anything else. Avoid a second overlapping rectangle.

![Sketching a closed rectangle. The illustration uses different dimensions.](assets/guide/ipad-cad-sketch.png)

## 2. Drive the width with a variable

1. Tap the horizontal dimension number. If only the edge highlights, zoom in and tap the number. Enter `60` and stay in the editor.
2. Open the function menu beside the input and create a variable from the current value. Note its suggested name. Check that the field now contains the variable name, then commit. You can also select an existing variable.
3. Open Variables and find the new row. Give it the unique name `signWidth` and expression `60`. Press Return. Check the reference and resolved length on the horizontal edge. Keep the original name if the proposed one is taken.
4. Set the vertical dimension to a fixed `20`. Temporarily change the width variable to `65`. Only the horizontal length should grow by 5 mm. Undo back to 60 before leaving the sketch.

**The number changed but the sketch did not?** Reopen the function menu on the dimension and select the variable. Typing a literal `60` looks identical initially but leaves the dimension independent. If both sides change, check whether they use the same variable.

## 3. Create one solid

Exit Sketching, select the interior and choose Features → Extrude. Set the distance to `3 mm` and select New Body. Check thickness from an oblique view, then inspect the outline from the front. Save, close and reopen. Locate the sketch, extrusion and variable again.

![Extrusion in the workbench. Use 3 mm in this exercise.](assets/guide/ipad-cad-solid.png)

Export `sign-r1.stl`. Change the expression for `signWidth` to `80` and commit. Avoid a second extrusion. Verify the original extrusion still reads 3 and measure all three dimensions.

| Revision | Profile area | Volume | Check |
| --- | ---: | ---: | --- |
| R1 | 1,200 mm² | 3,600 mm³ | 60 × 20 × 3 |
| R2 | 1,600 mm² | 4,800 mm³ | Width increases by 20 mm and volume by 1,200 mm³ |

Multiply the three measured dimensions for this solid straight extrusion. Measure the actual solid again after adding holes, taper or fillets.

## 4. Test recovery

- Undo the change. Expect width 60 and volume 3,600. Redo for 80 and 4,800. Reopen and edit once more to check that the relationship persisted.
- In a copy, expand the original extrusion in History. Change distance from 3 to 4. Expect 80 × 20 × 4 and 6,400 mm³. Undo this experiment before delivering R2.
- For a failed downstream feature, inspect the first failing sketch or extrusion. Rebuilding can change face and edge references. Use orientation and adjacent faces to identify any target you must reselect.

## 5. Check the recipient's version

Share `sign-r2.stl`. Open it in a second viewer using millimetres. Check bounds of 80, 20 and 3. A display of 8, 2 and 0.3 may describe the same object in centimetres. Check units before rescaling.

On Canvas, Done closes the editor. Apply to Canvas updates the original node. To compare alternatives, preserve the R1 node and use Create Branch for R2. Open each node again. When several nodes reference one document, enter from the intended node before applying.

## 6. Ask the assistant to revise the current model

> List the current sign's sketch, width variable, extrusion distance and body count. Only if this is one straight extrusion, change the bound width to 80 mm. Keep height 20 mm and thickness 3 mm. Add no bodies. Report measurements before and after. Stop and describe broken references.

Check the document in the tool record. If you receive only a new mesh, lose earlier steps or see an extra body, preserve the previous version and inspect the native project.
