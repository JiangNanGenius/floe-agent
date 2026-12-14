"""Read-only workshop exercise. Run with Python 3 from any directory."""
import hashlib
import sys
from pathlib import Path

root = Path(__file__).resolve().parent
errors = []
for line in (root / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
    digest, name = line.split("  ", 1)
    path = root / name
    if path.parent != root or path.is_symlink() or not path.is_file():
        errors.append("missing: " + name)
    elif hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        errors.append("changed: " + name)
if errors:
    print(*errors, sep="\n")
    sys.exit(1)
print("Workshop inputs match")
