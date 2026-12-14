<!-- docs-updated: 2026-12-14 -->
# Remote development · Verify the host, directory and result

[简体中文](REMOTE_WORKSHOP.zh-CN.md) · [Download the workshop files](https://www.floe-agent.com/docs/workshop.zip) · [All workshops](WORKSHOP.md)

Connect from iPhone or iPad to a Linux or Mac host you are authorized to use. Check a workshop folder and retrieve a report. You need an existing SSH account, a writable home directory and Python 3. The commands assume a Unix shell and require no administrator privileges.

## 1. Choose the connection

| Goal | Start here | Verify |
| --- | --- | --- |
| Inspect a directory yourself | Settings → Hosts and remote sessions → host → Terminal | The expected user and directory appear |
| Work from a task terminal | Task tools → Terminal → Remote SSH | Check the host and path again there |
| Run tasks remotely | Enable SSH in the host editor and opt into remote execution when needed | Check remote helper readiness and the task's selected target |
| View a desktop | Configure VNC and select the corresponding endpoint | Verify the desktop and input destination |

The first option suffices for these commands. Remote execution may involve checking or installing a helper. A logged-in terminal does not establish where the assistant's next command will run.

## 2. Save and identify the host

1. Add a device. Choose a descriptive name such as “Workshop test host”. Enter the address, port and username supplied by its administrator. Enable SSH.
2. Choose the account's password, imported key or device key. Use credential fields. Keep passwords, private keys and tokens out of chat and scripts.
3. If you have a verified fingerprint, pin it in the host key section. The default records the key on first use. Compare the first connection with a trusted console or administrator record. Stop on a changed fingerprint until you can explain the change.
4. Save and open Terminal for that host. Inspect these results locally. Redact hostnames and personal paths when reporting problems.

```sh
hostname
whoami
pwd
python3 --version
```

Stop before writing anything if the account or host is unexpected. Local and remote folders with the same name can contain different files.

## 3. Prepare a reproducible directory

Transfer the exercise ZIP to your remote home directory using your usual transfer method. Extract it into a fresh folder such as `workshop-r2`. Downloading on your device does not copy it to the host. Keep private keys and production data outside the exercise.

```sh
cd "$HOME/workshop-r2" && pwd
ls -1
```

Find `brief.txt`, `review.txt`, `verify.py` and `SHA256SUMS` at this level. If they are inside another folder, enter it. Review the script first. It reads the listed files and computes SHA-256 without networking or installing dependencies.

```sh
python3 verify.py
echo "$?"
```

Expect `Workshop inputs match` followed by `0`. Read the exit status immediately. The manifest checks changes against the downloaded set. It cannot independently establish provenance or tell whether the review's conclusions are right.

## 4. Keep evidence and introduce a failure

After confirming the directory, put the report outside it in a uniquely named file. Capture both output streams and save the exit status before displaying anything.

```sh
report=$(mktemp "$HOME/workshop-check.XXXXXX") && {
  python3 verify.py > "$report" 2>&1
  result=$?
  cat "$report"
  printf 'exit=%s report=%s\n' "$result" "$report"
}
```

Record the path printed on the final line. Retrieve that file using your usual transfer method. Record the time, revision and exit status separately, since the file contains only the check output.

Extract a second copy. In that copy alone, append one space to `brief.txt`. Expect `changed: brief.txt` and status 1. For `missing`, check transfer completeness and case. Multiple unexpected mismatches can indicate line-ending conversion. Preserve differences and compare with a fresh extraction. Leave the manifest intact.

## 5. Ask the assistant to check remotely

In a regular task authorized for the host, replace the sample name and specify the directory you verified.

> Check only the specified exercise folder on “Workshop test host”. Report the current host, user and working directory first. If they match, run python3 verify.py and return the exit status and affected filenames. Stop for an unavailable host or mismatched path. Do not create a local substitute or install software.

Expand the tool record. Correct the target if you see local Linux or a different host. When a job ID appears, follow that job and its logs before starting another copy.

## 6. Recover from a disconnect

| Last observed state | Next check |
| --- | --- |
| No authentication prompt | Host availability, network or VPN, saved address and port |
| Host key mismatch | Pause and verify identity independently |
| Authentication failed | Account, authentication method and corresponding public key on the host |
| Logged in but no script | Check `pwd`, `ls -1`, extraction depth and home directory |
| Lost connection after starting | Check the original job record or the saved report path for a manual command |
| Desktop works but terminal fails | Check SSH separately from VNC |

Recheck the directory, environment variables and process state after reconnecting. This read-only check can run again. For installs, uploads or deployments, verify destination state before repeating an action.
