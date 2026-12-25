"""Exercise argument handling without starting a tap or loading the helper."""
from pathlib import Path
import subprocess
import sys

binary = Path(sys.argv[1])


def check(args, code, message):
    result = subprocess.run([binary, *args], capture_output=True, text=True, timeout=5)
    assert result.returncode == code, (args, result.returncode)
    assert message in (result.stderr if code else result.stdout), args
    assert not (result.stdout if code else result.stderr), args


for mode in [[], ["--check"], ["--list-processes"], ["--default-devices"], ["--select-backend"]]:
    check([*mode, "--help"], 0, "Usage:")
    option = "--app" if mode == ["--select-backend"] else "--process"
    for value in [[], [""], [" \t "], ["--check"]]:
        check([*mode, option, *value], 2, option)

check(["--process", "fixture", "--process", " "], 2, "--process")
check(["--select-backend", "--app", "Phone", "--help"], 0, "Usage:")
check(["--version"], 0, (binary.resolve().parent / "VERSION").read_text().strip())
