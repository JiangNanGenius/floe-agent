# SPDX-License-Identifier: MPL-2.0
"""Arm Linux parent-death notification before the engine can receive a request."""

import ctypes
import os
import signal
import sys

if __name__ == "__main__":
    # Run in a fresh interpreter. A preexec_fn can deadlock in the threaded daemon.
    PR_SET_PDEATHSIG = 1
    parent = int(sys.argv[1])
    if ctypes.CDLL(None).prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0) != 0:
        sys.exit(1)
    if os.getppid() != parent:
        sys.exit(1)
    os.execv(sys.argv[2], sys.argv[2:])
