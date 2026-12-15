"""Run the native Mac review path with a synthetic OOXML document."""
from pathlib import Path
import json
import subprocess
import sys
import zipfile

app, out = map(Path, sys.argv[1:3])
out.mkdir(parents=True, exist_ok=False)
with zipfile.ZipFile(out / "fixture.docx", "w", zipfile.ZIP_DEFLATED) as package:
    package.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
    package.writestr("word/document.xml", '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Before</w:t></w:r></w:p></w:body></w:document>')
report = out / "checks.json"
with (out / "app.log").open("wb") as log:
    subprocess.run([app / "Contents/MacOS/Floe Agent", "--workbench-review-only",
                    "--unified-smoke-report", report], stdout=log, stderr=log, check=True, timeout=60)
checks = json.loads(report.read_bytes())
print(checks)
required = {"read", "boundedRequest", "otherTaskRejected", "unknownFieldRejected",
            "staleRejected", "copy", "original", "noOverwrite", "safeLink", "rejectHost",
            "proposal", "runningProtected", "officeFiles"}
assert all(checks.get(key) is True for key in required) and "error" not in checks, checks
