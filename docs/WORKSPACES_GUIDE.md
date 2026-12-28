<!-- docs-updated: 2026-12-29 -->
# Space and specialist workbenches

[简体中文](WORKSPACES_GUIDE.zh-CN.md) · [User manual](USER_GUIDE.md) · [Quickstart](QUICKSTART.md)

Task-based tutorials for Floe's personal library and dedicated workbenches: Space files and works, meetings, music, diagrams, manufacturing and 3D printing, the network toolbox, and chemistry projects. For models, tasks, Notes and Office basics, read the [user manual](USER_GUIDE.md) first.

## Which build do I need?

These instructions cover Floe 1.9.13 on iPhone and iPad. Some tools require compatible hardware or a local service.

Find your installed version in Settings → Diagnostics & About. Per-channel availability is tracked in [release and installation status](CURRENT_STATUS.md); the [release centre](https://www.floe-agent.com/en/releases) lists every published build.

## 1. Space: your files and works

![Space overview on an iPad with the Overview, Notes, Files and Toolbox tabs (Simplified Chinese).](assets/guide/ipad-space-overview.png)

*New screenshots in this guide show Floe 1.8.72 (393) in the iPad Simulator.*

Space is the sidebar home for everything you personally own in Floe: the Notes library plus a library of editable works and files.

Choose a workbench in **Overview** based on what you want to make. Name the project and choose where to keep it. Use **Continue working** or **Files** to reopen the project later.

| What you are working on | Which feature to use | Typical result |
| --- | --- | --- |
| Class notes, reading annotations or reference material | **Notes**. Keep handwritten and annotated pages in documents. | Notes you can keep adding to |
| Meeting audio, transcripts and decisions | **Meeting Notes**. Keep the audio, transcript and highlights together. | Recording, transcript and minutes |
| Evolving drafts, reference images and candidate designs | **Canvas in Creative Mode**. Arrange and compare objects on a board. | A board you can keep arranging |
| Processes, sequences, relationships or system structure | **Diagram**. Use shapes and connections to show relationships. | An editable diagram |
| Photo corrections, cover art or a transparent icon | **Drawing / image**. Work with text, strokes, selections and masks on layers. | An editable image project and a PNG or other image |
| Cutting clips, adding music and lining up subtitles | **Video**. Align picture, sound and captions on a timeline. | A video project and MP4 |
| Arranging melodies or keeping musical parts separate | **Music project**. Arrange notes, audio and instruments on tracks. | An editable song, audio or MIDI |
| Plans, parts, floors or circuits | **2D Design, 3D Design, Building Project or Electronics Design**. Choose according to whether you are working with dimensions, solids, storeys or circuits. | A drawing, solid, building project, schematic or PCB |
| Viewing geographic data or inspecting regions by field | **Map Editor**. Work with layers, features, attributes and coordinate systems. | A map project or layer data |
| Typesetting a paper, equations and references | **LaTeX document**. Edit the source and compile to inspect the result. | LaTeX project and PDF |
| A quick calculation, conversion or measurement | **Toolbox**. Open the utility for the immediate job. | A calculation, dimension or angle |

**First walkthrough:**

1. Open **Space** from the sidebar. It has four sections: Overview, Notes, Files and Toolbox.
2. Overview shows quick-access entries, pinned works, your folders, and Continue working (recently opened notes and works).
3. Files lists your works. Switch between list and thumbnails, and filter by type: documents, drawing/images, video, or CAD.
4. To start a particular kind of work, open its shortcut or workbench under **Overview**. To choose a destination first, open the folder under **Files**, then choose a type from **+**. Enter a name, check **Location**, and tap **Create**. Start blank notes and meetings from **Notes → +**.
5. Use import to bring in existing files, or **Browse other locations…** to reach all workspace files, archived chat files and kept (recovered) documents. Deleted works can be restored from **Recently Deleted**.

**Ownership and saving:**

- Works are stored in your personal on-device library. They do not belong to any chat task: deleting a chat never deletes a work, and deleting a work never touches task or project files. Export anything important before deleting.
- Editors save into the work itself. Close and reopen a work from Continue working to confirm its latest state; recovery copies stay under Kept documents until you accept the saved file.
- A work can carry its own assistant conversation (Work assistant, or Meeting assistant for meetings). That conversation is part of the work and keeps unsent drafts; granting assistant access to one work does not open any other file.

## 2. Meetings: record, transcribe, minutes

Meetings combine a personal notebook, live recording, transcription and AI minutes in one work, opened from Notes.

**First meeting:**

1. Open **Space → Notes → + → Meeting Note**, type a name and create it. In landscape, **My Notes** is on the left. Switch among **Transcript**, **Highlights** and **Meeting Assistant** on the right.
2. To capture a meeting, use **Start Recording** at the bottom right. To work with a file, open **Recordings and Media → Import Audio or Video**. Enable live transcription if needed, or transcribe a saved recording later.
3. Review the transcript under **Transcript** and organize minutes and to-dos under **Highlights**. Review highlights before inserting them into your notes.
4. Turn on **automatic AI minutes** to keep minutes updated from the transcript, or ask the meeting assistant to answer questions about this meeting and organize notes and to-dos. Unsent drafts are kept.
5. Export **Word or PDF text minutes** from the minutes-template menu, and send follow-up actions back into your task flow.

![A meeting note with separate notes, transcription, highlights and assistant areas (Simplified Chinese).](assets/guide/ipad-meeting-workbench.png)

**Continuous recording in newer builds:** Pause and resume within the same meeting's recording timeline. After ending the recording, play it back and tap a transcript segment to seek to its time. Rename existing speakers or merge identities that refer to the same person; speaker separation depends on the selected recognition service. Reopen the meeting to review its recording, timestamps and corrected transcript.

**Play an imported recording.** In **Recordings and Media**, select the imported file and tap **Play Full Recording**. The player appears at the bottom of the meeting screen. Pause or scrub to review it. In the transcript, select a timestamped segment to jump to its position. Check the transcript, highlights and action items before exporting minutes.

![The meeting player shows the synthetic WAV at the end of its three-second duration (Simplified Chinese).](assets/guide/ipad-meeting-playback.png)

**Limits:** recordings stay on device by default; cloud transcription uses a service you explicitly select and is billed by that provider. Transcription quality follows your recognition settings (see the user manual §16).

## 3. Music projects

Space music works keep arrangement, keyboard, mixer and DJ workflows in one project.

**First project:**

1. In Space → Files, create a **Music** work and name it.
2. The workbench offers arrangement plus dedicated surfaces: piano roll, drum grid, keyboard, and DJ decks, with a mixer and effects for tracks.
3. Import audio or MIDI material, or ask the assistant to propose edits; each proposal shows what changes before you accept it.
4. Save is automatic into the work. Render when you want an audio file, then check the receipt against the actual rendered file and share or export it from the work.

**Music in this test update:** In Score, switch between Staff and Numbered notation while editing and saving the same score. Open Performance sounds to choose synthesized instrument sounds for each part. Perform & add renders audio, inserts a new track at the current playhead and returns to the arrangement when complete. Ordinary playback is for auditioning. Switch back to Staff to see complex marks omitted from the numbered view.

**Record from the playhead in newer builds:** Move the playhead to the intended start, choose audio or MIDI recording, then perform. Existing unmuted tracks play alongside it and older clips are kept. Stop, audition the new clip on the same timeline, then save and reopen to check its position. Arrangement recording, asset previews, monitoring and DJ recording have their own controls; confirm Stop in the appropriate surface before leaving.

The keyboard uses the available height for its keys. On wide screens, Show inspector / Hide inspector opens or collapses the right inspector. Expand the lower editor for a larger performance area.

**Limits:** AI-assisted editing uses your configured models; playback and rendering run on device and follow the project's real capabilities.

## 4. Diagrams and the mixed canvas

**Diagram** works well when the sequence or relationship matters. For an approval process, give each action a shape and connect the shapes in order. Reopen the work from **Space → Files** to check that its shapes and links are complete. Review the assistant's proposed changes before applying them.

**Creative Mode Canvas** keeps notes, images, documents and options for a topic together. Select an object to edit its content, or move it to rearrange the board. When comparing several image or drawing versions, keep the deliverables in their workbenches and use the canvas to record references and comparisons. See [the free-form editing walkthrough](USER_GUIDE.md#15-canvas-images-audio-and-video).

## 5. Manufacturing and 3D printing

In CAD, use the tools menu to open slicing or CAM. After a model change, confirm geometry sync and recalculate before export.

**Machining walkthrough:**

1. Open your 2D/3D CAD design and enter Manufacturing. Choose the machine first.
2. Set stock, coordinates and operations; the assistant can read back the current object and suggest operations within the task's permissions.
3. Run the preview to watch material being removed along the toolpath; implemented collision checks are reported as they run.
4. Review the toolpath and export it. CAM does not start a machine. A preview cannot rule out every collision.

**3D printing walkthrough:**

1. From a CAD design or a file, prepare a print project; Floe copies the current geometry into it.
2. Arrange models on plates, add or duplicate parts, and adjust per-plate settings such as layer height and infill.
3. Pick a machine configuration: bed size, coordinate origin, nozzle offsets, custom start/end/tool-change G-code, and resin platform orientation for resin printers.
4. Slice; a completed slice opens Preview automatically, and the saved result stays bound to those parameters. Export the G-code your printer expects and check it in your slicer or host.

For Moonraker or OctoPrint, connect on the same local network. Review the G-code, send the file and check its status. Confirm the start on the printer. If sending stalls, check the printer queue before retrying.

In CAD, search the variables panel and tap the reference count to inspect affected objects. Preview expression changes before committing them.

In Slicing, select plates in the multi-plate review to slice only outdated results or re-slice all selected nonempty plates. Other plates retain their settings and results.

In CAM, select multiple operations to move them up or down together or duplicate them. Cancel discards the draft. After applying changes, regenerate toolpaths before review and export.

## 6. Network toolbox

Open **Space → Toolbox**. Choose a shortcut at the top, use the categories below, or search by tool name in the upper right. Toolbox holds both network sessions and day-to-day measurement tools.

![Toolbox shortcuts, categories and search (Simplified Chinese).](assets/guide/ipad-toolbox.png)

- **Diagnostics:** ping, traceroute, DNS, port checks, LAN discovery, Wi-Fi information and roaming checks. Wi-Fi names and BSSIDs are read only with system authorization; nothing scans until you start it.
- Connections include HTTP, WebSocket, MQTT, TCP, UDP, Bluetooth, terminals and VNC.
- **Analysis:** capture browser with packet-capture import (PCAP/PCAPNG); AI analysis reports progress, can be stopped, and times out honestly.
- **Utilities:** JSON formatting, encoding conversion, QR codes and checksums.

**Measurement and everyday tools in newer builds:** Choose a tool from the swipeable top entries, categories or search; the full list remains below.

- **Level, Motion Sensors, Compass, Pressure & Altitude:** start to see readings, use the offered zero, lock or recording controls, and stop collection when finished. Compass shows magnetic north; pressure-based altitude shows relative change.
- **Ruler & Protractor, Camera Measurement, Photo Measurement:** calibrate the screen ruler against a real object first. AR measurement needs supported hardware. In a photo, set a known reference length before measuring lengths, angles or areas on the same plane, then export annotations if needed. Recheck calibration after window or display changes.
- **Calculator & Converter, Location & Map:** evaluate expressions or swap units and copy results. After granting location access, inspect the position and accuracy, then explicitly save or share a place or send it to Notes.
- **Sound Analysis, Magnifier & Light, Scan & Recognize:** start the microphone or camera explicitly. Inspect relative audio levels and spectrum, zoom or freeze a view, or scan codes and text and export results. Audio readings are not calibrated environmental sound pressure.
- **Stopwatch and timers:** record laps, manage named countdowns and allow system alarms when prompted. See user manual §17 for multi-stage task timers; system alarms and the model's follow-up execution are separate outcomes.

A measurement covers one endpoint and path, not your whole network. Reports export only what you choose.

### Calculate, convert and measure

1. Open **Calculator and Conversion**, enter `2×3` in **Calculator**, and tap **Calculate**. The result, 6, also appears in **History**. Use the copy icon beside the result when you need it elsewhere.
2. Open **Unit Conversion**, choose **Length**, then millimetres and centimetres. Entering 1 gives 0.1 cm. Swap the units with the arrows to see 1 cm become 10 mm.
3. Return to Toolbox and open **Ruler and Protractor**. In **Angle**, drag the handles and read the angle between the lines. Before measuring a real length on screen, align the blue marks to a reference of known size, then finish calibration. Before calibration, length appears in screen points.

![The calculator returns 6 for 2×3 and lists the expression in history (Simplified Chinese).](assets/guide/ipad-calculator.png)

![The protractor shows an angle reading and the calibration panel (Simplified Chinese).](assets/guide/ipad-protractor.png)

### USB serial on iPad

In Space → Toolbox, open the serial assistant. USB appears only on supported iPads. Connect the adapter, select the device, match the baud rate and connect. If no port appears, check the data cable and allow Floe in iPad Settings → General → Drivers.

## 7. Chemistry projects

Create a **Chemistry project** from Space → New. The native structure editor saves structures into the project, calculation records stay attached to it, and structure images can be referenced from Notes. Heavy recalculation runs in your configured execution environment — check the environment before a long job.

<a id="8-coming-in-the-next-update--next-update-not-in-public-builds"></a>
## 8. Additional workbenches and build requirements

Choose a project type in Space.

- **LaTeX** — a project workbench, source folding and PDF full-text search, with retained reading/search state across full-screen changes.
- **Electronics/PCB** — schematic/PCB editing, canvas interaction, design-rule checks and synchronization; PCB-to-schematic updates include a difference preview and confirmation.
- **Biology and CAD engineering analysis** — additional native workbench entries in Space, with editing, preview and save/reopen work included in the release scope.

### Start a sketch in 3D Design

1. In **Space → Overview**, open **3D Design**, name it, and check its location. Open **Sketch** on the left for lines, rectangles, circles and other tools.
2. Choose **Sketch → Rectangle** and select a reference plane when prompted. To draw with your finger, enable **Touch drawing** using the hand icon on the left, then drag between opposite corners on the grid. Check that the four edges close. If dragging pans the view, check the switch, the rectangle tool and the current plane.
3. Tap **Exit Sketching** and select the interior of the closed profile. Under **Features → Extrude**, set the distance to `2 mm`, choose **New Body** and confirm. A `5 × 3 mm` rectangle should produce a solid `2 mm` thick. If you cannot select the interior, return to the sketch and look for gaps or overlaps.
4. Close and reopen the project by name in **Space → Files** to confirm the solid was saved. For a mesh delivery, use the share icon at the top and choose **STL → Save to Files**. Check its dimensions and orientation in the receiving app. Keep the 3D project for further editing. See the [unified 3D workbench](USER_GUIDE.md#3d-models-one-unified-workbench) for more.

![Rectangle sketching after choosing the ground plane in 3D Design (Simplified Chinese).](assets/guide/ipad-cad-sketch.png)

![The extruded solid is visible after reopening the 3D Design project from Space (Simplified Chinese).](assets/guide/ipad-cad-solid.png)

### Choose the right workbench

| What you want to work on | Where to start in Space | What to check |
| --- | --- | --- |
| Floor plans with rooms | **Overview → Building Project**. Choose a storey before editing walls, rooms or drawings. | Units, the selected storey, and which objects belong to it after reopening. |
| 2D lines and dimensions | **Overview → 2D Design**, or open an editable DXF or DWG from Files. | Selected layer, objects, dimensions and units. Save and reopen. |
| A typeset paper | **Overview → LaTeX Document**. Edit the project source and compile the PDF. | Build log and PDF pages. Keep both the project and the delivery PDF. |
| Schematics and PCB layouts | **Files → + → Electronics**. Edit the schematic before reviewing the component and net changes in PCB. | Review sync differences before applying and run design rule checks after routing. |
| Map data | **Files → … → Import geographic data…**, or choose **Map Editor** from the new-project menu. | Select a specific layer and check its coordinate system, visibility, attributes and exported geometry. |
| A molecule for a lesson | **Overview → Chemistry Project**. Open or draw a molecule in the structure editor. | Structure diagram, saved project and the status of any calculation. |
| Sequence material for teaching | **Overview → Biology Project**. Open a project and inspect a record or annotations. | Record name, annotation range, and which file is the original or an exported copy. |

Available formats and workbench options depend on the installed build.

### Building projects: position a cabinet and check what you share

> For [version 1.9.23 (451)](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.9.23) on iPhone and iPad. These steps still need on-device verification. If you’ll need the original in an older version, use **More → Save As… → Building project** to keep a copy before positioning the cabinet.

1. **What if a furniture download fails?** Go online, open **Plan & model → 2D Plan → Furniture** and try the download again. Floe checks for updated model and preview links as needed for the 399 existing Scopia and Blend Swap items. These corrections don’t add items or replace models in your project. These link updates don’t apply to Poly Haven.
2. **Position the cabinet.** Set the bays, shelves and doors in **Custom cabinets & sheets**, then tap **Save design for placement**. Return to the plan. If you’re drawing walls, tap **Finish walls**. Tap the sliders icon, choose **Plan options → Floor** and select a floor with a room. Reopen the menu and choose **Position cabinet**. Select a room. Use the bottom centre of the cabinet, excluding doors, for X, Y and lift in millimetres. Set rotation in degrees and tap **Apply**. Check the position and tap **Save project**. **Place at origin** creates a standalone cabinet.
3. **Resize or move it.** After changing dimensions or panel thickness, tap **Update model**. Check the cabinet at its existing position and tap **Save project**. To move it, return to **Position cabinet**. Leave **Apply saved design dimensions too** off if it appears and you only want to move the cabinet. When changing rooms, **Apply** checks a straight path. To change floors or get past a narrow doorway, choose **Reinstall in selected room… → Reinstall**. This removes the original cabinet from its room and checks only the destination.
4. **Check your changes.** Use **Undo** or **Redo** in the plan. Check the cabinet’s position and dimensions, save, then choose **More → Reopen**. If the saved version fails to load, the current layout and undo and redo history stay available. A successful reopen clears that history. If Floe reports different furniture positions in the plan and 3D, the project wasn’t saved. Undo or redo recent changes in Advanced tools, check both views and save again.

**Only sending a drawing?** When sharing a complete building or CAD project from **Save As…** or **Space**, pause at **Share the entire project?** and check for private models, textures and CAD recovery data. Previously saved attachments may still be included after undoing or removing an item. Restoring an older working copy and then saving or using Save As can bring attachments back. If unsure, tap **Cancel**. In **Sheets & delivery → Floor plans → Floor scope**, select one floor, tap **Export PDF**, preview it and share only that PDF.

### 2D Design: draw a rectangle and deliver a DXF

1. Create a drawing in **Space → Overview → 2D Design**. Check that the upper-right unit is **mm**, enable **Touch drawing** on the left, and choose **Rectangle**. Drag between two corners on the grid. The example measures `6 × 4 mm` with a `20 mm` perimeter. If the size differs, check the units, snapping and all four corners.
2. Use the share icon at the top, choose **DXF**, and choose a destination in Files. Open the DXF in the receiving CAD app to check that the profile is closed and its dimensions match the project.
3. Tap **Done**, then reopen the drawing by name in **Space → Files** and check its four edges. Use this drawing when continuing in Floe.

![The selected 2D rectangle measures 6 × 4 mm, with a 20 mm perimeter (Simplified Chinese).](assets/guide/ipad-cad-rectangle.png)

### Maps: import, edit attributes and export GeoJSON

1. Choose a GeoJSON file in **Space → Files → … → Import geographic data…**. Select its layer on the left, then tap **Fit layer** in the map toolbar. A small region may be hard to see at the initial world scale. Check that the layer is visible and contains features, then verify its coordinate system.
2. Open **Table**, select a feature and tap the field to edit. Press Return to apply the value and wait for it to save. For a test polygon with a `name` field, give it a new name while keeping its boundary. Reopen the project and the attribute table to confirm the value persisted.
3. Touch and hold the specific layer row and tap **Export layer** to open **Export data / project**. Choose **GeoJSON** and turn off **Include all vector layers** when you only want the selected layer. With the coordinate-system field left blank, GeoJSON uses **EPSG:4326**. Name the export and tap **Apply**. Open the result and check the feature count, attributes and geometry.
4. If the import reports **Unexpected EOF**, export a complete file again from the original GIS project or check whether the copy was truncated, then retry. Once it succeeds, open the new project in **Space → Files** to verify the layer.

![The imported polygon is visible after selecting its layer and zooming to it (Simplified Chinese).](assets/guide/ipad-map-fit.png)

![The attribute table shows the saved text value 42 in the name field (Simplified Chinese).](assets/guide/ipad-map-attributes.png)

![The export result links to the generated GeoJSON file (Simplified Chinese).](assets/guide/ipad-map-export.png)

### Multi-sheet PCB schematics

Keep power, control and interface circuits on separate sheets in one .floeeda project that shares a single PCB.

1. On the schematic, tap + in the sheet strip to add a sheet. Tap a name to switch sheets. Use「…」to rename or reorder the current sheet or create a subsheet. Search the sheet list by sheet name, reference designator or label.
2. Select a net label and set its scope in Properties. Local connects within one sheet. For a shared signal, use matching Global labels at both ends.
3. For a parent–child connection, set the label on the subsheet to Hierarchical port. Return to the parent sheet, tap …, choose the subsheet and port, then tap the canvas to place the pin. Run the electrical check to find unmatched ports.
4. Save and reopen the same file in the IDE. Schematic exports include a numbered SVG for each sheet with its name in the filename.

Select a hierarchical port to jump back to its pin on the parent. Renaming the pair updates both ends in one undo step. Keep a same-named signal in an unrelated circuit local to its own sheet.

Ask the project assistant to “List unmatched ports by sheet, connect PWM only between Controller and Driver, then check and locate both ends.”

Save the project. Open Review & deliver at the top of the assistant and choose the board if prompted. Fix blocking issues and check again. Open the report and ZIP before sharing. Keep drafts separate from final files.

## Saving, exporting and help

- Confirm saves by closing and reopening the work; keep recovery copies until the accepted file checks out.
- Export or share before deleting; deleted works are recoverable from Recently Deleted only on the same device.
- Questions and bug reports: [GitHub Issues](https://github.com/JiangNanGenius/floe-agent/issues) (primary support channel); describe the build, device and steps. Diagnostics uploads are voluntary and carry no response-time guarantee — never include passwords, keys or private files.

[User manual](USER_GUIDE.md) · [Quickstart](QUICKSTART.md) · [Documentation index](README.md)
