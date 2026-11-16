# kvmd 4.234 targets Python 3.14, where annotations are evaluated lazily (PEP 649), and relies on it:
# e.g. kvmd/plugins/msd uses a TYPE_CHECKING-only import in a signature. Trixie has 3.13.
# "from __future__ import annotations" gives 3.13 the same lazy behaviour; kvmd never reads
# annotations at runtime, so this is safe. Usage: python3 py313-compat.py <dir>
import pathlib
import sys

FUTURE = "from __future__ import annotations\n"

for path in pathlib.Path(sys.argv[1]).rglob("*.py"):
    lines = path.read_text().splitlines(keepends=True)
    if FUTURE in lines:
        continue
    for (i, line) in enumerate(lines):
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            # No kvmd module starts with a docstring; fail loudly if one ever does
            assert not stripped.startswith(('"""', "'''")), path
            lines.insert(i, FUTURE)
            path.write_text("".join(lines))
            break
