<!-- docs-updated: 2026-12-14 -->
# Turn a manual check into a scheduled task

[简体中文](AUTOMATION_LAB.zh-CN.md) · [Download exercise files](https://www.floe-agent.com/docs/field-report.zip) · [Understand the survey](FIELD_REPORT.md) · [Android schedules](ANDROID_GUIDE.md#9-scheduled-and-condition-tasks)

Check three sites every week on iPhone or iPad. A successful run should create a new Markdown report. A missing site should produce a useful error. Stop after section 4 if you only need reports. Section 5 uses an auxiliary model and project environment to build a separate MCP tool for reuse.

## 1. Establish a working baseline

Unzip the exercise into a dedicated project. Keep `sites.csv` and `check.py` together. Start a regular task in that project with a tool-capable model. Open a local terminal from the task tools.

```sh
pwd
ls
python3 --version
python3 check.py sites.csv
```

If you see only the extracted folder, move into it. For missing Python, check tools in the project environment. Keep the search for these files inside the project.

Expect `East 2 52 26.0`, `West 1 12 12.0` and `Total 64`. Read the script. It requires A, B and C exactly once each, with their assigned districts and nonnegative integer readings. Adjust and retest the rules before using more sites, decimals or negative readings.

## 2. Generate a report and deliberately fail a check

Use Agent mode with permission to execute and save. Use the practice data first. Your model may receive the contents.

> Find check.py and sites.csv together in this project. Run python3 check.py sites.csv. Keep both inputs intact. Only on success, write a new Markdown file in reports containing the run time, input filename, count, sum and mean per district, and the overall total. Include date and time down to seconds in the filename and choose a new name on collision. Reply with its relative path. On failure, quote the error and stop without writing a report. Do not invent data or send anything externally.

Check the file, time and numbers. Copy the CSV to `trial.csv` and remove C. Replace **both** occurrences of `sites.csv` in the request with `trial.csv` and repeat.

| Inspect | Expected | Needs correction |
| --- | --- | --- |
| Command record | Read trial.csv | Still used sites.csv |
| Error | Identifies missing C | Substitutes zero |
| reports | The first file remains and no success file was added | Overwrote the first file or reused its numbers |

Restore `sites.csv` in the instructions. Reopen the first file to confirm it persisted.

## 3. Create a weekly schedule and test it

Open Task Center from the sidebar and choose the calendar button to schedule a task.

| Field | Example |
| --- | --- |
| Name | Monday site check |
| Instructions | Use the original section 2 request including inputs, outputs and failure behaviour |
| Workspace | The project where the manual run succeeded |
| Repeat | Weekly, Monday at 09:00 |
| Time zone | Check the bottom of the form against the intended local time |

Find the saved schedule on Home. Note the next occurrence before choosing Run Now. Open the new run from history and follow its file link. **Run Now adds a run and keeps the original schedule.** Disable it after testing if you do not need weekly checks.

Each occurrence has a separate task. Include the exact filename and location instead of “last week's table.” The schedule retains the chosen model, workspace, environment and permission policy. These are checked again at execution. Review the actual run after changing your setup.

## 4. Receive the file in Shortcuts

1. Open Automation from the saved schedule row. Check its name, time zone and suggested trigger. Add the shortcut and confirm in the system sheet.
2. Edit the shortcut. In Run Scheduled Task, set Schedule to Monday site check. Adding the shortcut alone can leave this field empty.
3. For a system trigger, create a Time of Day automation. Use the suggested weekday and time, select the shortcut and choose Run Immediately. If device and schedule time zones differ, convert the instant and adjust the weekday across midnight.
4. First use a successful run from history as input to Get Run Files → Quick Look. Leave Include Partial Results off. Once the report appears, change the input to the run returned by the previous action after waiting for completion. Add Save File only after verifying the result.
5. For an empty list, check completion, verified artifacts and the identity of the input run. Text-only answers can produce no files. Include partial results only when investigating an unfinished or failed run.

For a one-off run, turn off the repeating system automation after success. Use an in-app schedule for fixed intervals. To check a report once after a particular run succeeds, choose the success trigger and select that run. It does not follow subsequent weekly runs.

### No report in the morning

- **No new history item** — Check enablement, next occurrence, time zone and the selected schedule. Reselect it if you replaced a similarly named schedule.
- **Waiting for the app** — Open Floe and inspect the occurrence. iOS controls background opportunities and missed periods may be combined. Check history before rerunning.
- **Task exists, file missing** — Inspect the workspace, model, permissions and last command. Restore missing site C before retrying.
- **Two reports** — Compare run times and records. Look for a manual run or duplicate schedule before disabling anything.

## 5. Turn the calculation into an MCP tool

To reuse the calculation in different projects, give the tool only numbers. Let each caller choose its own files and output. Use Connect MCP for an existing service. This exercise creates one.

![Find the add menu in Skill Hub.](assets/guide/ipad-skill-hub.png)

Choose a tool-capable auxiliary model in Settings. Prepare a separate project and working environment. Open Skill Hub → + → Create MCP service. Name it `SiteStats`, choose the project, then its environment. Keep port 8080 if available. Enter this request.

> Add a summarize_sites tool accepting an object with only a values field. Require 1 to 100 nonnegative integers. Return count, sum and mean. Reject empty arrays, strings and negative values with an error naming the invalid field. Compute in memory, access no files or network, require no credentials and preserve the template service_status check.

Choose Create. Open the task to review changes. Generation, build, startup and verification are separate steps. Choose Add Connection when available. After leaving the panel, return to the recent operation instead of creating another service.

In a task with access to this connection, ask “Call summarize_sites on SiteStats and show the raw tool result. Do not calculate it yourself.” Send each input separately. Expand the tool record to check service, tool, arguments and response.

| Input | Expected result |
| --- | --- |
| `{"values":[21,31]}` | count 2, sum 52, mean 26 |
| `{"values":[12,21,31]}` | count 3, sum 64, mean approximately 21.33 |
| `{"values":[]}` | Explicit error, no zero mean |
| `{"values":[12,"21"]}` | Type error identifying values |

A successful `service_status` check establishes service availability only. For a missing custom tool, check the generated name, saved connection and task access. For incorrect results, return to the creation task with the failing input, expected result and actual tool record.

### Where did creation stop?

| Symptom | Check | Continue |
| --- | --- | --- |
| Create is unavailable | Project, environment, instructions and any operation still running | Reselect the environment after changing projects |
| Missing model | A tool-capable auxiliary model is selected | Return to the record and resume |
| Startup failed | Build result, port and existing services | Check ownership before stopping any service |
| Changed check files or interruption | Review template edits in the task | Resolve the issue and resume verification before adding a connection |
| Stop pending | The stop request has not completed | Retry stopping if needed and check status before reusing the port |

When finished, check the app schedule and system automation separately. Stop a test service from the owning task's service controls. Keep the inputs and a known good report to repeat the four checks after changes.
