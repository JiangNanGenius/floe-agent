// SPDX-License-Identifier: MPL-2.0
#define _GNU_SOURCE
#include "CFloeProcess.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

static int capture_pipe(int fds[2]) {
    if (pipe(fds) < 0) return errno;
    for (int i = 0; i < 2; ++i) {
        if (fds[i] <= STDERR_FILENO) return EBADF;
        if (fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0) return errno;
    }
    return fcntl(fds[0], F_SETFL, O_NONBLOCK) < 0 ? errno : 0;
}

int floe_spawn(const char *workspace, const char *command, const char *task,
               const char *run, pid_t *pid, int *out, int *err) {
    posix_spawnattr_t attr;
    posix_spawn_file_actions_t actions;
    int rc = posix_spawnattr_init(&attr);
    if (rc) return rc;
    rc = posix_spawn_file_actions_init(&actions);
    if (rc) { posix_spawnattr_destroy(&attr); return rc; }

    int a[2] = {-1, -1}, b[2] = {-1, -1};
    char *wd = NULL, *tid = NULL, *rid = NULL;
    sigset_t reset, empty;
    sigemptyset(&empty);
    sigemptyset(&reset);
    sigaddset(&reset, SIGTERM);
    sigaddset(&reset, SIGINT);
    sigaddset(&reset, SIGPIPE);
    if (asprintf(&wd, "FLOE_WORKSPACE=%s", workspace) < 0 ||
        asprintf(&tid, "FLOE_TASK_ID=%s", task) < 0 ||
        asprintf(&rid, "FLOE_RUN_ID=%s", run) < 0) { rc = ENOMEM; goto cleanup; }

    char *env[] = {"PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                   "LANG=C.UTF-8", "TERM=dumb", wd, tid, rid, NULL};
    char *args[] = {"sh", "-c", (char *)command, NULL};
#define CHECK(call) do { rc = (call); if (rc) goto cleanup; } while (0)
    CHECK(capture_pipe(a));
    CHECK(capture_pipe(b));
    CHECK(posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP |
                                    POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK));
    CHECK(posix_spawnattr_setpgroup(&attr, 0));
    CHECK(posix_spawnattr_setsigdefault(&attr, &reset));
    CHECK(posix_spawnattr_setsigmask(&attr, &empty));
    CHECK(posix_spawn_file_actions_addchdir_np(&actions, workspace));
    CHECK(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0));
    CHECK(posix_spawn_file_actions_adddup2(&actions, a[1], 1));
    CHECK(posix_spawn_file_actions_adddup2(&actions, b[1], 2));
#ifdef __linux__
    CHECK(posix_spawn_file_actions_addclosefrom_np(&actions, 3));
#endif
    CHECK(posix_spawn(pid, "/bin/sh", &actions, &attr, args, env));
    *out = a[0]; *err = b[0];
cleanup:
    if (rc && a[0] >= 0) close(a[0]);
    if (rc && b[0] >= 0) close(b[0]);
    if (a[1] >= 0) close(a[1]);
    if (b[1] >= 0) close(b[1]);
    free(wd); free(tid); free(rid);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    return rc;
}

// Keep the PID reserved until the group is stopped, even if sh exits first.
int floe_exited(pid_t pid) {
    siginfo_t info = {0};
    if (waitid(P_PID, pid, &info, WEXITED | WNOHANG | WNOWAIT) < 0)
        return errno == EINTR ? 0 : -1;
    return info.si_pid == pid;
}

int floe_reap(pid_t pid, int *by_signal) {
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return -1;
    *by_signal = WIFSIGNALED(status);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}
