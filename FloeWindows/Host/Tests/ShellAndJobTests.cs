// SPDX-License-Identifier: MPL-2.0
// exec.shell and background jobs: approval gate, hosts, timeouts, output
// bounds, job lifecycle. Windows-only (self-skip elsewhere).

using Floe.Windows.Host;

namespace Floe.Windows.Host.Tests;

public static class ShellAndJobTests
{
    public static void Register(List<(string Name, Func<Task> Body)> checks)
    {
        checks.Add(Test.Check("capture.exact.unterminated.bytes", () =>
        {
            // Same byte sequence as Apple's vectors.json. No child process.
            var sample = "头部足够\n" + string.Concat(Enumerable.Repeat("甲乙🌊\n", 30000))
                + "中段唯一\n" + string.Concat(Enumerable.Repeat("丙丁\n", 50000)) + "末尾唯一";
            var capture = new BoundedCapture(FloeLimits.MaxBackgroundOutputBytes);
            Require.True(capture.Append("stdout", sample), "captured");
            var page = capture.Read();
            Require.Equal(sample, page.Stdout, "no invented final LF");
            Require.True(!page.StdoutTruncated && page.StdoutBytes == 680038, "byte count");
            var cap = new BoundedCapture(8);
            cap.Append("stdout", "甲乙🌊");
            cap.Append("stderr", "x");
            var bounded = cap.Read();
            Require.Equal("甲乙", bounded.Stdout, "cut in the middle of an emoji");
            Require.True(bounded.StdoutBytes == 10 && bounded.StderrBytes == 1 &&
                         bounded.StdoutTruncated && bounded.StderrTruncated, "both source cuts remain visible");
            return Task.CompletedTask;
        }));

        checks.Add(Test.Check("jobs.reject.foreground.before.approval", () =>
        {
            using var fx = HostFixture.Workspace();
            foreach (bool wait in new[] { true, false })
            {
                fx.ApproveNext(false);
                var inner = fx.Args(("command", "jobID=not-a-receipt"), ("background", false));
                var ex = Require.ThrowsAsync<HostToolException>(() =>
                    fx.Host.ExecuteAsync("jobs.submit", fx.Args(("tool", "exec.shell"),
                        ("arguments", inner.ToJsonString()), ("wait", wait)), "agent", CancellationToken.None));
                Require.True(ex.Code == HostErrorCode.ValidationFailed, "rejected before shell");
                Require.True(!ex.Message.Contains("not-a-receipt"), "no command in error");
                Require.True(fx.Approvals.Count == 0 && fx.Output.Count == 0, "neither prompt nor output");
            }
            return Task.CompletedTask;
        }));

        checks.Add(Test.Check("shell.approval.sees.exact.command", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            fx.ApproveNext(false);
            var command = "echo marker-123";
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("exec.shell", fx.Args(("command", command), ("host", "cmd")),
                    "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.Denied, "unapproved command denied");
            Require.Equal("1", fx.Approvals.Count.ToString(), "one approval asked");
            var (_, detail) = fx.Approvals[0];
            Require.Equal("high", fx.Approvals[0].Risk, "shell risk is high");
            Require.Contains(detail, command, "approval shows the exact command");
            Require.True(!ex.Message.Contains(command), "denial does not return the command");
            Require.Contains(detail, "host=cmd", "approval names the host");
        }));

        checks.Add(Test.Check("shell.chinese.working.folder", async () =>
        {
            Require.Windows("Unicode working directory");
            using var fx = HostFixture.Workspace();
            Directory.CreateDirectory(Path.Combine(fx.Root,"项目 目录"));
            foreach (var host in new[] { "cmd", "powershell" })
            {
                var result = await fx.Host.ExecuteAsync("exec.shell",fx.Args(("host",host),("cwd","项目 目录"),
                    ("command",host == "cmd" ? "cd" : "(Get-Location).Path")), "agent",default);
                Require.Contains(result,"项目 目录","Unicode working directory");
            }
        }));

        checks.Add(Test.Check("shell.cmd.echo.exit.zero", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "echo hello-stdout"), ("host", "cmd")), "agent", CancellationToken.None);
            Require.Contains(result, "exit=0", "cmd echo exit code");
            Require.Contains(result, "hello-stdout", "cmd stdout captured");
            Require.True(fx.Output.Any(line => line.Contains("[stdout] hello-stdout", StringComparison.Ordinal)),
                "stdout streamed to output callback");
        }));

        checks.Add(Test.Check("shell.powershell.runs", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "Write-Output ps-ok")), "agent", CancellationToken.None);
            Require.Contains(result, "exit=0", "powershell exit code");
            Require.Contains(result, "ps-ok", "powershell output");
        }));

        checks.Add(Test.Check("shell.stdin.piped", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "findstr \"^\""), ("host", "cmd"), ("stdin", "piped-line\r\n")),
                "agent", CancellationToken.None);
            Require.Contains(result, "piped-line", "stdin delivered");
        }));

        checks.Add(Test.Check("shell.hard.timeout.reports.124", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "ping -n 4 127.0.0.1 >NUL"), ("host", "cmd"),
                    ("timeout", 1), ("timeoutPolicy", "hard")), "agent", CancellationToken.None);
            Require.Contains(result, "exit=124", "hard timeout kills and reports 124");
            Require.Contains(result, "timedOut=true", "timeout recorded");
        }));

        checks.Add(Test.Check("shell.advisory.timeout.never.kills", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "ping -n 2 127.0.0.1 >NUL"), ("host", "cmd"),
                    ("timeout", 0.5)), "agent", CancellationToken.None);
            Require.Contains(result, "exit=0", "advisory timeout does not kill");
            Require.Contains(result, "timeoutAdvisory=0.5", "advisory recorded");
        }));

        checks.Add(Test.Check("shell.output.cap.truncates", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var result = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "1..2000 | ForEach-Object { \"line$_\" }"),
                    ("maxOutputBytes", 1024)), "agent", CancellationToken.None);
            Require.Contains(result, "stdoutTruncated=true", "capture truncated at cap");
        }));

        checks.Add(Test.Check("shell.env.runtime.paths.blocked", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("exec.shell",
                    fx.Args(("command", "echo x"), ("env", fx.Args(("PATH", "C:\\")))),
                    "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "PATH override refused");
        }));

        checks.Add(Test.Check("shell.cwd.confined.to.workspace", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("exec.shell",
                    fx.Args(("command", "echo x"), ("cwd", "..")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "cwd dotdot refused");
        }));

        checks.Add(Test.Check("shell.wsl.host.gated.by.HasWsl", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            if (ToolHost.HasWsl)
            {
                var result = await fx.Host.ExecuteAsync("exec.shell",
                    fx.Args(("command", "echo wsl-ok"), ("host", "wsl")), "agent", CancellationToken.None);
                Require.Contains(result, "wsl-ok", "wsl command ran");
            }
            else
            {
                var ex = Require.ThrowsAsync<HostToolException>(() =>
                    fx.Host.ExecuteAsync("exec.shell",
                        fx.Args(("command", "echo x"), ("host", "wsl")), "agent", CancellationToken.None));
                Require.True(ex.Code == HostErrorCode.Unsupported, "wsl refused when unavailable");
            }
        }));

        checks.Add(Test.Check("jobs.background.lifecycle", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var started = await fx.Host.ExecuteAsync("exec.shell",
                fx.Args(("command", "echo jobmark & ping -n 30 127.0.0.1 >NUL & echo jobdone"),
                    ("host", "cmd"), ("background", true)), "agent", CancellationToken.None);
            Require.Contains(started, "jobID=job-", "background returns job id");
            var jobId = started.Split(' ').First(field => field.StartsWith("jobID=", StringComparison.Ordinal))[6..];

            var status = await fx.Host.ExecuteAsync("jobs.status", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
            Require.Contains(status, "status=running", "job running");

            var received = false;
            for (int i = 0; i < 80 && !received; i++)
            {
                var snapshot = await fx.Host.ExecuteAsync("jobs.result", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
                received = snapshot.Split("[stdout]\n").Last().Contains("jobmark", StringComparison.Ordinal);
                if (!received) await Task.Delay(50);
            }
            Require.True(received, "received first echo before cancellation");
            var cancelled = await fx.Host.ExecuteAsync("jobs.cancel", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
            Require.Contains(cancelled, "status=cancelled", "cancel acknowledged");

            var after = await fx.Host.ExecuteAsync("jobs.status", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
            Require.Contains(after, "status=cancelled", "job settled cancelled");

            var result = await fx.Host.ExecuteAsync("jobs.result", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
            Require.Contains(result, "jobmark", "captured output readable");
            Require.True(!result.Split("[stdout]\n").Last().Contains("jobdone", StringComparison.Ordinal), "killed before second echo");
        }));

        checks.Add(Test.Check("jobs.submit.wait.false.then.collect", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var arguments = System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, object?>
            {
                ["command"] = "echo submit-ok",
                ["host"] = "cmd",
            });
            var submitted = await fx.Host.ExecuteAsync("jobs.submit",
                fx.Args(("tool", "exec.shell"), ("arguments", arguments), ("wait", false)),
                "agent", CancellationToken.None);
            var jobId = submitted.Split(' ').First(field => field.StartsWith("jobID=", StringComparison.Ordinal))[6..];
            for (var i = 0; i < 50; i++)
            {
                var status = await fx.Host.ExecuteAsync("jobs.status", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
                if (status.Contains("status=completed", StringComparison.Ordinal))
                {
                    break;
                }
                await Task.Delay(100);
            }
            var result = await fx.Host.ExecuteAsync("jobs.result", fx.Args(("jobID", jobId)), "agent", CancellationToken.None);
            Require.Contains(result, "submit-ok", "detached job result collected");
        }));

        checks.Add(Test.Check("jobs.submit.wait.true.returns.result", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var arguments = System.Text.Json.JsonSerializer.Serialize(new Dictionary<string, object?>
            {
                ["command"] = "echo waited-result",
                ["host"] = "cmd",
            });
            var result = await fx.Host.ExecuteAsync("jobs.submit",
                fx.Args(("tool", "exec.shell"), ("arguments", arguments)), "agent", CancellationToken.None);
            Require.Contains(result, "status=completed", "wait settled");
            Require.Contains(result, "waited-result", "wait returned output");
        }));

        checks.Add(Test.Check("jobs.rejects.unknown.target", async () =>
        {
            Require.Windows("exec.shell");
            using var fx = HostFixture.Workspace();
            var ex = Require.ThrowsAsync<HostToolException>(() =>
                fx.Host.ExecuteAsync("jobs.submit",
                    fx.Args(("tool", "exec.localPython"), ("arguments", "{}")), "agent", CancellationToken.None));
            Require.True(ex.Code == HostErrorCode.ValidationFailed, "unsupported target refused");
        }));
    }
}
