#!/usr/bin/env python3
"""Run persistent offline regression tests from any working directory."""
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
SUITES = (
    "startup.lua",
    "mathpreview_protocol.lua",
    "mathpreview_layout.lua",
    "mathpreview_speed.lua",
    "web_smoke.lua",
    "aipaste_output.lua",
    "markdown_headings.lua",
    "markdown_toc.lua",
    "proofreading_prompt.py",
    "kitty_parser_unit.py",
    "startup_config.py",
)


def main():
    if not shutil.which("nvim"):
        raise SystemExit("nvim is required to run the editor regression tests")
    failed = []
    for name in SUITES:
        path = ROOT / "tests" / name
        if not path.is_file():
            failed.append(name)
            print(f"FAIL {name}: suite missing", flush=True)
            continue
        argv = (
            ["nvim", "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", str(path)]
            if path.suffix == ".lua" else [sys.executable, str(path)]
        )
        print(f"\nRunning {name}", flush=True)
        try:
            result = subprocess.run(argv, cwd=ROOT, timeout=120)
            if result.returncode != 0:
                failed.append(name)
        except subprocess.TimeoutExpired:
            print(f"FAIL {name}: exceeded 120 seconds", flush=True)
            failed.append(name)
    if failed:
        raise SystemExit("Failed suites: " + ", ".join(failed))
    print(f"\nAll {len(SUITES)} offline suites passed")


if __name__ == "__main__":
    main()
