#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
dest=${1:?bundle directory required}
[[ -d "$dest" ]]
cd "$(dirname "$0")/.."
install -d "$dest/Tools"
install -m755 Tools/floe_tools.py "$dest/Tools/"
ln -s Tools/floe_tools.py "$dest/floe-tools"
