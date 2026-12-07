#!/usr/bin/env python3
"""Load the real config with representative filetypes; never contact a model."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# Markdown's lazy ftplugin reload silently unmaps two already-missing mappings.
CHECK = r"""
assert(vim.v.errmsg == "" or (vim.bo.filetype == "markdown"
  and vim.v.errmsg == "E31: No such mapping"), vim.v.errmsg)
assert(vim.fn.exists(":AIPaste") == 2, "Advanced Paste setup missing")
assert(vim.fn.exists(":MathPreview") == 2, "MathPreview setup missing")
assert(vim.fn.maparg("<leader>nB", "n") ~= "", "aerial toggle mapping missing")
assert(vim.fn.maparg("<leader>nb", "n") ~= "", "aerial open/jump mapping missing")
if vim.bo.filetype == "csv" then
  assert(vim.b.col ~= nil, "csv.vim ftplugin did not initialize b:col")
end
if vim.bo.filetype == "markdown" then
  for _, mode in ipairs({"n", "i"}) do
    for _, key in ipairs({"<S-Down>", "<S-Left>", "<S-Right>"}) do
      assert(vim.fn.maparg(key, mode) ~= "", mode .. " mapping missing: " .. key)
    end
  end

  local source = vim.api.nvim_get_current_buf()
  local source_win = vim.api.nvim_get_current_win()
  assert(vim.wait(2000, function()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.b[vim.api.nvim_win_get_buf(win)].markdown_toc then return true end
    end
    return false
  end), "startup did not open the TOC")
  assert(vim.api.nvim_get_current_win() == source_win, "startup TOC stole focus")
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.b[vim.api.nvim_win_get_buf(win)].markdown_toc then
      assert(vim.api.nvim_win_get_position(win)[2]
        < vim.api.nvim_win_get_position(source_win)[2], "TOC must open to the left")
      assert(not vim.wo[win].number and not vim.wo[win].relativenumber,
        "TOC must not show line numbers")
      local sl = vim.api.nvim_win_call(win, function()
        return require("statusline").statusline()
      end)
      assert(sl:find("toc:", 1, true), "TOC statusline lost the buffer name: " .. sl)
      assert(not sl:find("TOC: ", 1, true),
        "TOC statusline names the TOC twice: " .. sl)
    end
  end
  assert(vim.api.nvim_win_get_width(source_win)
    - vim.fn.getwininfo(source_win)[1].textoff >= 80, "startup TOC is too wide")
  local text = vim.api.nvim_buf_get_lines(source, 0, -1, false)
  local file = vim.api.nvim_buf_get_name(source)
  local scratch = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(source_win, scratch)
  vim.bo[scratch].filetype = "markdown"
  local function keys(seq)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "mx", false)
  end
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, {"## section", "", ""})
  vim.api.nvim_win_set_cursor(source_win, {3, 0})
  vim.cmd("normal! zv")
  keys("<S-Down>Title<Esc>")
  assert(vim.deep_equal(vim.api.nvim_buf_get_lines(scratch, 0, -1, false),
    {"## section", "", "## Title"}), "normal heading insertion changed spacing")
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false,
    {"# Top", "", "## Folded", "body", "### Nested", "hidden", "## Next", "tail"})
  vim.cmd("normal! zR")
  vim.api.nvim_win_set_cursor(source_win, {3, 0})
  vim.cmd("normal! zc")
  assert(vim.fn.foldclosed(3) == 3, "real Markdown fold setup failed")
  keys("<S-Right>")
  assert(vim.fn.getline(3) == "### Folded" and vim.fn.getline(5) == "#### Nested"
    and vim.fn.getline(7) == "## Next", "closed Markdown fold did not shift recursively")
  keys("<S-Left>")
  assert(vim.fn.getline(3) == "## Folded" and vim.fn.getline(5) == "### Nested",
    "closed Markdown fold did not promote recursively")
  keys("<S-Down>Sibling<Esc>")
  assert(vim.deep_equal(vim.api.nvim_buf_get_lines(scratch, 0, -1, false),
    {"# Top", "", "## Folded", "body", "### Nested", "hidden", "",
      "## Sibling", "## Next", "tail"}), "new heading was inserted inside the folded section")
  assert(vim.fn.foldclosed(3) == 3 and vim.fn.foldclosed(8) == -1,
    "closed Markdown fold opened or swallowed the new heading")
  vim.api.nvim_win_set_buf(source_win, source)
  vim.api.nvim_buf_delete(scratch, {force = true})

  local preview = vim.fn.maparg(" sP", "n", false, true).callback
  local jobstart, system, zellij = vim.fn.jobstart, vim.fn.system, vim.env.ZELLIJ
  local preview_win, starts
  vim.env.ZELLIJ = "1"
  vim.fn.jobstart = function(argv, opts)
    starts = (starts or 0) + 1
    preview_win = vim.api.nvim_get_current_win()
    assert(vim.api.nvim_get_current_buf() ~= source, "preview needs its own buffer")
    assert(vim.api.nvim_buf_get_name(0) == "", "preview buffer must start empty")
    assert(opts.term, "preview must run in a Neovim terminal")
    assert(vim.deep_equal(argv, {
      "sh", "-c", "mdcat --ansi " .. vim.fn.shellescape(file) .. " | less -R",
    }), "unexpected preview command")
    return 1
  end
  preview()
  vim.fn.jobstart = jobstart
  assert(starts == 1, "preview job did not start")
  assert(vim.api.nvim_get_current_win() == preview_win, "preview did not receive focus")
  assert(vim.api.nvim_win_get_buf(source_win) == source, "source window changed buffer")
  assert(vim.bo[source].buftype == "", "source became a terminal")
  assert(vim.deep_equal(vim.api.nvim_buf_get_lines(source, 0, -1, false), text),
    "preview changed the source text")
  assert(vim.api.nvim_win_get_position(preview_win)[2]
    > vim.api.nvim_win_get_position(source_win)[2], "preview must open to the right")
  vim.api.nvim_win_close(preview_win, true)
  vim.cmd("stopinsert")

  vim.env.ZELLIJ = nil
  local viewed = false
  vim.fn.system = function(argv)
    assert(vim.deep_equal(argv, {"zathura", "--fork", "/tmp/nvim-current-md.pdf"}),
      "non-zellij preview changed")
    viewed = true
    return ""
  end
  preview()
  vim.fn.system, vim.env.ZELLIJ = system, zellij
  assert(viewed, "non-zellij preview did not use zathura")
end
local messages = vim.api.nvim_exec2("messages", {output=true}).output
assert(not messages:find("CSV Syntax:", 1, true), messages)
assert(not messages:find("Error in", 1, true), messages)
"""
CHECK_COMMAND = (
    "local ok, err = xpcall(function() " + CHECK.replace("\n", " ")
    + " end, debug.traceback); if not ok then io.stderr:write(tostring(err)); vim.cmd('cquit') end"
)

for suffix in ("md", "tex", "csv"):
    result = subprocess.run(
        ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
         "--cmd", "let g:mathpreview_enabled = v:false",
         "--cmd", "set columns=120",
         str(ROOT / "tests" / "fixtures" / f"startup.{suffix}"),
         "+lua " + CHECK_COMMAND, "+qa!"],
        cwd=ROOT, text=True, capture_output=True, timeout=45,
    )
    assert result.returncode == 0, (
        f"{suffix} startup exited {result.returncode}:\n{result.stdout}{result.stderr}"
    )
    assert "E5113" not in result.stderr, result.stderr
    print(f"startup_config: {suffix} passed")

for columns in (100, 104, 105, 120, 200):
    quit_check = (
        "vim.schedule(function() "
        f"if #vim.api.nvim_list_wins() ~= {1 if columns < 105 else 2} "
        "or vim.bo.filetype ~= 'markdown' "
        "or (#vim.api.nvim_list_wins() == 2 and vim.api.nvim_win_get_width(0) "
        "- vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff < 80) "
        "then vim.cmd('cquit') "
        "else vim.cmd('quit') end end)"
    )
    # from 127 columns on the 80-text-column cap stops binding, so the TOC
    # width cap (a third of the terminal) needs its own assertion up there
    if columns >= 127:
        quit_check = quit_check.replace(
            "then vim.cmd('cquit') ",
            "or (function() for _, w in ipairs(vim.api.nvim_list_wins()) do "
            "if vim.b[vim.api.nvim_win_get_buf(w)].markdown_toc "
            f"and vim.api.nvim_win_get_width(w) > math.floor({columns} * 1 / 3) "
            "then return true end end return false end)() "
            "then vim.cmd('cquit') ",
        )
    result = subprocess.run(
        ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
         "--cmd", "let g:mathpreview_enabled = v:false",
         "--cmd", f"set columns={columns}",
         str(ROOT / "tests" / "fixtures" / "startup.md"), "+lua " + quit_check],
        cwd=ROOT, text=True, capture_output=True, timeout=15,
    )
    assert result.returncode == 0, (
        f"markdown startup/quit at {columns} columns:\n{result.stdout}{result.stderr}"
    )
    print(f"startup_config: markdown startup/quit at {columns} columns passed")

EMPTY_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    assert(vim.bo.filetype == "markdown", "empty-file TOC stole focus")
    assert(#vim.api.nvim_list_wins() == 2, "empty-file TOC did not open")
    local found = false
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.b[buf].markdown_toc then
        found = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "(no headings found)"
      end
    end
    assert(found, "missing no-headings hint")
    vim.cmd("quit")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
with tempfile.TemporaryDirectory(prefix="markdown-startup-", dir="/tmp/opencode") as tmp:
    for name, text in (("empty", ""), ("paragraph", "No headings here.\n"), ("new", None)):
        path = Path(tmp) / f"{name}.md"
        if text is not None:
            path.write_text(text)
        result = subprocess.run(
            ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
             "--cmd", "let g:mathpreview_enabled = v:false",
             "--cmd", "set columns=120", str(path),
             "+lua " + EMPTY_CHECK.replace("\n", " ")],
            cwd=ROOT, text=True, capture_output=True, timeout=15,
        )
        assert result.returncode == 0, (
            f"{name} markdown startup:\n{result.stdout}{result.stderr}"
        )
        print(f"startup_config: {name} markdown TOC passed")

# aerial (tagbar replacement): opens on demand with treesitter symbols, on the
# right, never wider than a third of the terminal; plain toggle keeps focus
# and a second toggle closes it.
# No "--" comments inside AERIAL_CHECK: the runner collapses newlines, so a
# Lua line comment would swallow the whole script.
AERIAL_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    assert(vim.bo.filetype == "python", "fixture not detected as python")
    local source_win = vim.api.nvim_get_current_win()
    local function press(lhs)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
    end
    local leader = vim.g.mapleader or "\\"
    local function aerial_win()
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "aerial" then return win end
      end
      return nil
    end
    press(leader .. "nB")
    assert(vim.wait(3000, function()
      local win = aerial_win()
      return win ~= nil
        and vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(win)) > 1
    end), "aerial window did not open with symbols")
    assert(vim.api.nvim_get_current_win() == source_win,
      "leader nB toggle stole focus")
    assert(aerial_win() ~= nil
      and vim.api.nvim_win_get_position(aerial_win())[2]
        > vim.api.nvim_win_get_position(source_win)[2], "aerial must open to the right")
    assert(vim.api.nvim_win_get_width(aerial_win()) <= math.floor(vim.o.columns * 1 / 3),
      "aerial is wider than a third of the terminal: "
        .. vim.api.nvim_win_get_width(aerial_win()))
    local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(aerial_win()), 0, -1, false)
    local found_symbols = false
    for _, l in ipairs(lines) do
      if l:find("Container", 1, true) then found_symbols = true end
    end
    assert(found_symbols and #lines >= 4, "treesitter symbols missing: "
      .. table.concat(lines, "|"))
    press(leader .. "nB")
    assert(vim.wait(2000, function() return aerial_win() == nil end),
      "second nB toggle did not close aerial")
    press(leader .. "nb")
    assert(vim.wait(3000, function() return aerial_win() ~= nil end),
      "leader nb did not open aerial")
    assert(vim.api.nvim_get_current_win() == aerial_win(),
      "leader nb did not move the cursor into the outline")
    vim.cmd("qa!")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
with tempfile.TemporaryDirectory(prefix="aerial-startup-", dir="/tmp/opencode") as tmp:
    path = Path(tmp) / "symbols.py"
    path.write_text(
        "def top_level():\n    pass\n\n\n"
        "class Container:\n    def method(self):\n        pass\n\n\n"
        "def other():\n    pass\n"
    )
    result = subprocess.run(
        ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
         "--cmd", "let g:mathpreview_enabled = v:false",
         "--cmd", "set columns=120", str(path),
         "+lua " + AERIAL_CHECK.replace("\n", " ")],
        cwd=ROOT, text=True, capture_output=True, timeout=45,
    )
    assert result.returncode == 0, (
        f"aerial startup:\n{result.stdout}{result.stderr}"
    )
    print("startup_config: aerial outline passed")

# <C-w>N / <C-w>P: move the current buffer to the next/previous tab page,
# creating one at the edges; a source tab whose only window moved collapses.
# No "--" comments inside these blocks: the runner collapses newlines, so a
# Lua line comment would swallow the whole script.
TABMOVE_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    local function press(lhs)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
    end
    local function scratch(name)
      local b = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(b, 0, -1, false, { name })
      vim.api.nvim_buf_set_name(b, name)
      return b
    end
    local a, b = scratch("bufA"), scratch("bufB")
    vim.api.nvim_win_set_buf(0, a)
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, b)
    vim.cmd("tabprevious")
    assert(vim.fn.tabpagenr() == 1 and vim.api.nvim_win_get_buf(0) == a, "test setup failed")
    press("<C-w>N")
    assert(#vim.api.nvim_list_tabpages() == 1,
      "the emptied source tab should collapse when its only window moved")
    assert(vim.api.nvim_win_get_buf(0) == a, "buffer A did not arrive in the next tab")
    assert(#vim.fn.getbufinfo(b) == 1, "buffer B got lost by the move")
    press("<C-w>P")
    assert(#vim.api.nvim_list_tabpages() == 1 and vim.fn.tabpagenr() == 1
      and vim.api.nvim_win_get_buf(0) == a,
      "moving left from the first (collapsed to one) tab must recreate it before")
    local c = scratch("bufC")
    vim.cmd("vnew")
    vim.api.nvim_win_set_buf(0, c)
    vim.cmd("wincmd w")
    assert(vim.api.nvim_win_get_buf(0) == a, "test setup failed (tab 1)")
    press("<C-w>P")
    assert(#vim.api.nvim_list_tabpages() == 2 and vim.fn.tabpagenr() == 1,
      "moving left from the first tab must create a tab before it")
    assert(vim.api.nvim_win_get_buf(0) == a, "buffer A did not move to the created tab")
    vim.cmd("tabnext")
    assert(vim.api.nvim_win_get_buf(0) == c, "the split-off window C did not survive the move")
    vim.cmd("tabprevious")
    press("2<C-w>N")
    assert(#vim.api.nvim_list_tabpages() == 2 and vim.fn.tabpagenr() == 2
      and vim.api.nvim_win_get_buf(0) == a,
      "2<C-w>N did not create a tab after the last and move buffer A there")
    vim.cmd("qa!")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
result = subprocess.run(
    ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
     "--cmd", "let g:mathpreview_enabled = v:false",
     "+lua " + TABMOVE_CHECK.replace("\n", " ")],
    cwd=ROOT, text=True, capture_output=True, timeout=30,
)
assert result.returncode == 0, (
    f"tab move:\n{result.stdout}{result.stderr}"
)
print("startup_config: C-w N/P tab move passed")

TABLINE_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    for _, group in ipairs({ "TabLine", "TabLineSel", "TabLineFill" }) do
      assert(vim.fn.hlexists(group) == 1, "colorscheme missing highlight group " .. group)
    end
    local M = require("statusline")
    local function listed(name)
      local b = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_lines(b, 0, -1, false, { name })
      vim.api.nvim_buf_set_name(b, name)
      return b
    end
    local a, b = listed("alpha.txt"), listed("beta.txt")
    vim.api.nvim_win_set_buf(0, a)
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, b)
    local tl = M.tabline()
    assert(tl:find("│", 1, true), "tabs are not visually separated: " .. tl)
    assert(tl:find("TabLineSel", 1, true) and tl:find("TabLine#", 1, true),
      "tabline does not style active/inactive tabs: " .. tl)
    assert(tl:find("beta.txt", 1, true), "tab name missing: " .. tl)
    assert(tl:find("+", 1, true), "modified tab has no + marker: " .. tl)
    vim.cmd("qa!")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
result = subprocess.run(
    ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
     "--cmd", "let g:mathpreview_enabled = v:false",
     "+lua " + TABLINE_CHECK.replace("\n", " ")],
    cwd=ROOT, text=True, capture_output=True, timeout=30,
)
assert result.returncode == 0, (
    f"tabline:\n{result.stdout}{result.stderr}"
)
print("startup_config: tabline styling passed")

TABLEVIEW_INSERT_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    local tv = require("tableview")
    tv.viewers.stub = {
      bin = "sleep", desc = "stub viewer for tests",
      argv = function(p) return { "sh", "-c", "sleep 30" } end,
    }
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      { "| a | b |", "|---|---|", "| 1 | 2 |" })
    vim.api.nvim_buf_set_option(0, "filetype", "markdown")
    vim.defer_fn(function()
      tv.open("stub")
      vim.defer_fn(function()
        assert(vim.fn.mode() == "t", "table viewer did not open in Terminal mode")
        assert(vim.bo.buftype == "terminal", "table viewer is not a terminal buffer")
        vim.cmd("qa!")
      end, 400)
    end, 200)
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
result = subprocess.run(
    ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
     "--cmd", "let g:mathpreview_enabled = v:false",
     "+lua " + TABLEVIEW_INSERT_CHECK.replace("\n", " ")],
    cwd=ROOT, text=True, capture_output=True, timeout=30,
)
assert result.returncode == 0, (
    f"tableview terminal insert:\n{result.stdout}{result.stderr}"
)
print("startup_config: sc-im viewer opens in Terminal mode passed")

BALEIA_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    assert(lines[1] == "green red", "ANSI codes were not stripped: " .. vim.inspect(lines))
    local ns = vim.api.nvim_get_namespaces().BaleiaColors
    assert(ns ~= nil, "baleia did not create its highlight namespace")
    local marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
    assert(#marks >= 2, "baleia did not colorize the ANSI runs")
    vim.cmd("qa!")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
with tempfile.TemporaryDirectory(prefix="baleia-startup-", dir="/tmp/opencode") as tmp:
    path = Path(tmp) / "scrollback.dump"
    path.write_bytes(b"\x1b[32mgreen\x1b[0m \x1b[31mred\x1b[0m\n")
    result = subprocess.run(
        ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
         "--cmd", "let g:mathpreview_enabled = v:false", str(path),
         "+lua " + BALEIA_CHECK.replace("\n", " ")],
        cwd=ROOT, text=True, capture_output=True, timeout=30,
    )
    assert result.returncode == 0, (
        f"baleia:\n{result.stdout}{result.stderr}"
    )
    print("startup_config: baleia ANSI colorize passed")

# Markdown tables must survive columns added in the viewer: sc-im saves the
# extra column into the .tab file, so the read-back render has to widen past
# the separator row instead of clipping to the original column count.
MD_WIDEN_CHECK = r"""
vim.schedule(function()
  local ok, err = xpcall(function()
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      { "before", "", "| fruit | count |", "| ----- | ----- |",
        "| apple | 3     |", "| pear  | 5     |", "", "after" })
    local t = require("tableview").detect(0, 3)
    assert(t and t.kind == "markdown", "markdown table not detected")
    local rows = t.rows
    rows[1][3] = "note"
    rows[2][3] = "42"
    local lines = t.render(rows)
    assert(lines[1] == "| fruit | count | note |", "header: " .. lines[1])
    assert(lines[2] == "|-------|-------|------|",
      "separator must fill the column width: " .. lines[2])
    assert(lines[3] == "| apple | 3     | 42   |", "value row: " .. lines[3])
    assert(lines[4] == "| pear  | 5     |      |",
      "rows without the new cell are padded: " .. lines[4])
    local plain = t.render({ { "a", "b" }, { "c", "d" } })
    assert(plain[1] == "| a | b |" and plain[2] == "|---|---|",
      "compact table round trip changed: " .. vim.inspect(plain))
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      { "| a | b |", "|:--|--:|", "| 1 | 2 |" })
    local t2 = require("tableview").detect(0, 1)
    local out = t2.render(t2.rows)
    assert(out[1] == "| a | b |" and out[2] == "|:--|--:|",
      "alignment colons must survive: " .. vim.inspect(out))
    vim.api.nvim_buf_set_lines(0, 0, -1, false,
      { "| fruit | count |", "|:--|--:|", "| a | 3.00 |" })
    local t3 = require("tableview").detect(0, 1)
    local out3 = t3.render(t3.rows)
    assert(out3[1] == "| fruit | count |", "header kept: " .. out3[1])
    assert(out3[2] == "|:------|------:|", "realign-style separator: " .. out3[2])
    assert(out3[3] == "| a     |  3.00 |", "right-aligned cell padding: " .. out3[3])
    vim.cmd("qa!")
  end, debug.traceback)
  if not ok then io.stderr:write(tostring(err)); vim.cmd("cquit") end
end)
"""
result = subprocess.run(
    ["nvim", "--headless", "-u", str(ROOT / "init.lua"), "-i", "NONE", "-n",
     "--cmd", "let g:mathpreview_enabled = v:false",
     "+lua " + MD_WIDEN_CHECK.replace("\n", " ")],
    cwd=ROOT, text=True, capture_output=True, timeout=30,
)
assert result.returncode == 0, (
    f"markdown widen:\\n{result.stdout}{result.stderr}"
)
print("startup_config: markdown table widened by viewer columns passed")
