<!-- docs-updated: 2026-12-24 -->
# Practical tutorials for iPhone and iPad

[简体中文](IOS_RECIPES.zh-CN.md) · [Installation and models](QUICKSTART.md) · [Full manual](USER_GUIDE.md) · [Space and workbenches](WORKSPACES_GUIDE.md)

These examples use [GitHub 1.8.101](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.101). Versions vary by channel. Check the installed version in Settings if a control is missing.

## Turn a sentence into a file

Try the sample “Outline due Wednesday. Budget undecided.” Ask “Save this as plan.md in the current folder. Separate confirmed items from open questions. Use only the facts supplied.” To discuss first, add “List the steps and wait for my confirmation before writing.”

## Build an offline page

Create an empty project, choose a model with tool support and send this request.

> Create index.html in this folder. Make an offline stargazing checklist with a flashlight, jacket and water. Use checkboxes and show the packed count at the top. Keep styles and scripts in the file. Load no external resources.

Preview `index.html` from the task files. Check two items and look for a count of 2. Ask “Add a reset button to the same file and keep all three items.” Reopen the preview and check that reset returns the count to zero. If you only get a code block, check that the active mode permits writes and ask for the project file explicitly. This example needs no Linux installation.

## Chat, memory and search

To keep chat history while excluding content from long-term memory, say “Skip memory this turn” or “Pause memory for this conversation.” Resume from the current turn with “Resume memory.” Skipped content stays excluded. To discard the conversation when you leave, start a temporary chat first ([manual, section 19](USER_GUIDE.md)).

Test a provider in Settings → Web Search. Jina Search uses your own API key. Google Vertex AI Search covers the public sites configured in your Google Cloud search app. Try the title of a known page and open the cited source.

## Find tools in Space

On recent iPhone builds, use the top of Space to switch between Overview, Notes, Files and Toolbox. Search for a tool such as Navigation. Returning to Toolbox restores the previous category. On iPad, open Space from the sidebar.

## Maps and multiple stops

1. On iPhone open Space → Toolbox and search for Navigation. In a regular chat with route planning, try “Walk from the station to the library, pass through the park and stop at the café.” Grant location access if using your current position.
2. Check the city for each result. Compare alternatives and distinguish pass-through points from stops. Long routes show an overall estimate across segments. Open transit legs in Apple Maps.
3. Save your route and reopen it from the original conversation. Review proposed changes to remaining stops before confirming them.
4. With Device Sync (Beta), saved routes can travel with an authorized conversation to a paired device. Opt-in location tracks stay on this device, where you can view and delete them.

## Linux startup, packages and diagnostics

1. Start shared Linux under Settings → Execution Environment. Optional prestart when Floe opens is off by default. Wait for readiness and run `pwd` in the task terminal to verify the directory.
2. In the 1.8.101 Linux terminal, select an environment and add essentials, development, science, media or graphics tools as needed. For spreadsheet analysis, install the science tools and run `python3 -c "import pandas; print(pandas.__version__)"` in that environment.
3. For a blank window, run the graphics check. Device detection, offscreen rendering and the project window each have separate results. For video, test codecs separately and update offline acceleration tools before testing H.264.
4. If startup stalls, copy the latest log from Settings. Record the stage and elapsed time, retry with the existing disk and redact personal paths before sharing logs.

## From meeting audio to a reminder

Record yourself reading “Lin proposed a Wednesday review. Correction, we settled on Friday. Lin will send the draft. We will decide the budget next time.” This tests a correction, an owner and an unknown amount.

1. Create a Meeting Note from Space → Notes → +. In Recordings and media, import the clip. Play the entire recording to confirm the correction is audible before transcription. A cloud transcription provider receives the material.
2. Tap the timestamped correction in Transcript to listen again. With multiple recordings, check the active source. A speaker mentioning Lin may be someone else. Verify identity before renaming or merging speakers.
3. Choose a minutes template and ask the meeting assistant the question below. Enable automatic AI minutes only if you want continuous updates. Review decisions and to-dos in Highlights.
4. Choose Insert in notes on the verified summary. Check the insertion point in your personal notes. They are separate from generated minutes, so avoid inserting the same summary twice.

> Group the discussion into decisions, corrections, open questions and actions. Quote the source for each decision. List owners and deadlines separately. Mark missing facts as unconfirmed. Do not treat the meeting date as the draft deadline.

**Check the answer.** Friday is the final review date. Wednesday was superseded. Lin owns the draft. Its deadline and the budget remain open. If Friday appears as the draft deadline, ask for the supporting quote and remove unsupported attribution.

![Compare personal notes, the transcript and highlights.](assets/guide/ipad-meeting-workbench.png)

### Send one action to Reminders

In Highlights → Decisions and to-dos, look for “Lin to send the draft.” Add it manually if missing. Open the Follow up bell on the open item. Completed items disable this action.

Use “Confirm Lin's draft deadline” as the title. Put the meeting name and quote in Notes and source. Set a personal reminder time only if needed. **Create reminder writes to your default system list.** Cancel here for a dry run. If you create it, open Reminders and check the list, note and time.

If creation is unconfirmed, search Reminders first. Keep an existing item. Choose Checked: no reminder exists and confirm a retry only if it is absent. From Export meeting, choose Word or PDF text minutes. Open the export and find Friday and the unconfirmed items. Keep the original audio separately.

## Update a schematic and PCB in both directions

Suppose board references changed and you want those new references on the schematic without changing values or footprints. Work on a practice project or copy. Record a component's reference, value, footprint and network names first.

### Establish a pair of linked objects

1. Open Space → Files → + → Circuit Design. Use an existing two-pin part or place a two-pin resistor. Note its reference, for example R1. Check the footprint for the two corresponding pads.
2. Wire to the pins and inspect network names. Run Check schematic in the checks menu and locate each reported item. For crossing wires, inspect junctions and network membership.
3. Choose Update PCB from schematic. Locate the selected schematic component on the board, then locate the part back on the schematic. If the footprint assignment is unsynchronized, update the PCB from the schematic first.
4. Record the active copper layer, track width and intended net. Check that both pads and the track belong to that net. Refill changed copper zones and wait for completion before checking board rules.

### Send only references back

Use a copy with a changed board reference. Assume the schematic still reads R1 and the board uses an otherwise unused R101.

1. Choose Update schematic from PCB. Select the correct board if several exist. Enable References only. Disable Values and Footprint assignments.
2. Wait for comparison. Inspect R1 → R101 under Changes to apply. Review any other entries too. Switches apply to categories of fields. Selecting one component does not guarantee a one-component update. Cancel if the scope is wrong.
3. Choose Update. Reopen and locate R101 in both directions. Compare values, footprints and nets with your notes. Repeat schematic and board checks. Inspect Coverage and details.

| What blocks an update? | Next step |
| --- | --- |
| No changes | Verify board, direction, chosen fields and saved differences |
| Duplicate or empty reference | Fix board references before comparing again |
| Unlinked footprint or missing part | Check the original schematic and skipped footprints |
| Multiple footprints for one part | Locate each one and resolve the duplicate association on the copy |
| Missing pad assignment | Compare pin and pad numbers even if counts agree |
| Routing, filling or comparing | Wait and review the refreshed differences. Edits invalidate earlier check results. |

Save and reopen the project before output. Reports cover only the listed checks. Verify exported files against the intended production process separately.
