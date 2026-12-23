# SPDX-License-Identifier: MPL-2.0
"""Isolated bilingual Avalonia navigation checks, followed by a real process restart."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import uuid

app, output = [Path(x).resolve() for x in sys.argv[1:3]]
search_only = sys.argv[3:] == ["--search"]
pages_only = sys.argv[3:] == ['--pages']
move_only = sys.argv[3:] == ['--move']
batch_only = sys.argv[3:] == ["--batch"]
files_only = sys.argv[3:] == ['--files']
output.mkdir(parents=True, exist_ok=True)
for language in (('zh','zh-compact','en-wide','en') if search_only else ('zh','en') if files_only else ('zh','zh-compact','en')):
    with tempfile.TemporaryDirectory() as temp:
        profile = uuid.uuid4().hex
        root = Path(temp)/('FloeSmoke-'+profile)
        for step in (('search',) if search_only else ('pages',) if pages_only else ('move','moved','background-moved') if move_only else ('handoff',) if files_only else ('batch','audit') if batch_only else ('edit','reopen')):
            stage = language+'-'+step
            env = dict(os.environ,TEMP=temp,TMP=temp,TMPDIR=temp,FLOE_TEST_DRAFT_ID=profile,
                       FLOE_TEST_DESKTOP=stage,FLOE_TEST_IMAGES=str(output))
            result = subprocess.run([app,'--smoke-test'],cwd=temp,env=env,timeout=70)
            log = root/(stage+'.log')
            print(stage)
            if log.exists():
                print(log.read_text(),end='')
            if (root/'failure.log').exists():
                raise SystemExit((root/'failure.log').read_text())
            if result.returncode or not log.exists():
                raise SystemExit('App exited without completing '+stage)
