#!/usr/bin/env python3
"""Load the real config with representative filetypes; never contact a model."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CHECK = r"""
assert(vim.v.errmsg == "", vim.v.errmsg)
assert(vim.fn.exists(":AIPaste") == 2, "Advanced Paste setup missing")
assert(vim.fn.exists(":MathPreview") == 2, "MathPreview setup missing")
if vim.bo.filetype == "csv" then
  assert(vim.b.col ~= nil, "csv.vim ftplugin did not initialize b:col")
end
local messages = vim.api.nvim_exec2("messages", {output=true}).output
assert(not messages:find("CSV Syntax:", 1, true), messages)
"""

for suffix in ("md", "tex", "csv"):
    result = subprocess.run(
        ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
         "--cmd", "let g:mathpreview_enabled = v:false",
         str(ROOT / "tests" / "fixtures" / f"startup.{suffix}"),
         "+lua " + CHECK.replace("\n", " "), "+qa!"],
        cwd=ROOT, text=True, capture_output=True, timeout=45,
    )
    assert result.returncode == 0, (
        f"{suffix} startup exited {result.returncode}:\n{result.stdout}{result.stderr}"
    )
    assert "E5113" not in result.stderr, result.stderr
    print(f"startup_config: {suffix} passed")
