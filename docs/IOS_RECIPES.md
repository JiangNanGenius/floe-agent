<!-- docs-updated: 2026-12-14 -->
# Practical tutorials for iPhone and iPad

[简体中文](IOS_RECIPES.zh-CN.md) · [Installation and models](QUICKSTART.md) · [Full manual](USER_GUIDE.md) · [Space and workbenches](WORKSPACES_GUIDE.md)

These examples use [1.8.101](https://github.com/JiangNanGenius/floe-agent/releases/tag/v1.8.101). Versions vary by channel. Check the installed version in Settings if a control is missing.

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
4. Saved routes can sync with an authorized conversation to a paired device. Opt-in location tracks stay on this device, where you can view and delete them.

## Linux startup, packages and diagnostics

1. Start shared Linux under Settings → Execution Environment. Optional prestart when Floe opens is off by default. Wait for readiness and run `pwd` in the task terminal to verify the directory.
2. In the 1.8.101 Linux terminal, select an environment and add essentials, development, science, media or graphics tools as needed. For spreadsheet analysis, install the science tools and run `python3 -c "import pandas; print(pandas.__version__)"` in that environment.
3. For a blank window, run the graphics check. Device detection, offscreen rendering and the project window each have separate results. For video, test codecs separately and update offline acceleration tools before testing H.264.
4. If startup stalls, copy the latest log from Settings. Record the stage and elapsed time, retry with the existing disk and redact personal paths before sharing logs.
