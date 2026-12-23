# Run and retrieve a directory summary on a Linux host

[简体中文](LINUX_CLI.zh-CN.md) · [Desktop workflow](DESKTOP_WORKFLOW.md)

> **Next release preview** — This walkthrough is for Linux hosts with floe-linux installed. No standalone installer is linked here.

## Check your terminal

In Bash on the Linux host, check the executable and its built-in help.

```bash
command -v floe-linux
floe-linux help task run
floe-linux help task list
```

The first line should print the executable path. If it prints nothing, check the package instructions and PATH. A mobile Linux environment, Windows WSL or a Linux desktop does not establish that the command is installed here. Guest images, source archives and mobile runtimes are unsuitable as CLI installers.

## Try a single file

Choose unused paths. This exercise creates a sample file in your account, scans only the example workspace and stores state separately. Change both names throughout if either path exists. Stop if directory creation fails. A directory summary needs no model, key or device service.

```bash
mkdir "$HOME/floe-guide-work" &&
  printf '%s\n' 'Pine Grove' > "$HOME/floe-guide-work/brief.txt"
state=(--mode execution --state-root "$HOME/.floe-guide-state")
scope=("${state[@]}" --workspace "$HOME/floe-guide-work" --owner "$(id -un)")
floe-linux task init "${state[@]}"
floe-linux task run "${scope[@]}" --summary
floe-linux task list "${state[@]}" --limit 5 --human
```

Wait for the foreground command to finish. Match the time in the list and copy the run ID. If the list is empty, check the state directory before starting another run. To watch progress while the command runs, open a second terminal and use the full command below.

```bash
floe-linux task status --mode execution --state-root "$HOME/.floe-guide-state" --human
```

## Recover the same result after a disconnect

Return to the first Bash window. If it closed, re-enter the `state=(...)` line above. Run the next line on its own. Paste the run ID at the prompt and press Enter.

```bash
read -r -p 'Run ID: ' RUN
```

Read the events and wait up to 30 seconds.

```bash
floe-linux task events "${state[@]}" --run "$RUN" --after 0
floe-linux task wait "${state[@]}" --run "$RUN" --timeout 30
```

On reconnect, replace `0` with the last received `sequence`. Exit code 124 means the wait expired. The task may still be running. Check its status. After completion, retrieve the result. Match the run ID and inspect the directory summary.

```bash
floe-linux task results "${state[@]}" --run "$RUN" --body
```

- **Script output** — `task list` and `task status` default to JSON. Use `--compact` for one line or `--human` for interactive reading. Do not combine them.
- **Stale run** — Check the original process, files and any external effects first. Consult `floe-linux help task recover` only for a confirmed `stale` run. Recovery records a failure and does not restart the task.
- **Interactive chat** — After configuring a model and service, use `floe-linux chat "${scope[@]}" --interactive` in the window that still has `scope`. Find a chat in `/history` and use `/resume UUID` with its own conversation ID. The summary run has a different ID. Exit with `/quit`. Keep keys out of commands.
