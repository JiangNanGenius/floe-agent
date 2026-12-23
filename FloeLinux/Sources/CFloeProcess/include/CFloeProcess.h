// SPDX-License-Identifier: MPL-2.0
#pragma once
#include <sys/types.h>

// The caller owns both read ends and must reap the leader exactly once.
int floe_spawn(const char *workspace, const char *command, const char *task,
               const char *run, pid_t *pid, int *out, int *err);
int floe_exited(pid_t pid);
int floe_reap(pid_t pid, int *by_signal);
