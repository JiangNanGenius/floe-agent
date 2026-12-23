# SPDX-License-Identifier: MPL-2.0
"""Run the actual desktop sidebar, using a synthetic local picker result."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

app, images = [Path(s).resolve() for s in sys.argv[1:]]
images.mkdir(exist_ok=True, parents=True)
for language in ('zh', 'en'):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, TEMP=tmp, TMP=tmp, TMPDIR=tmp, FLOE_TEST_TOOLBOX=language, FLOE_TEST_IMAGES=str(images))
        child = subprocess.Popen([app, '--smoke-test'], cwd=tmp, env=env)
        root = Path(tmp) / ('FloeSmoke-' + str(child.pid))
        try:
            code = child.wait(timeout=75)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        if (root / 'failure.log').exists():
            raise SystemExit((root / 'failure.log').read_text())
        assert code == 0
        print(language)
        print((root / 'toolbox-passed').read_text(), end='')
