-- Markdown TOC sidebar tests (lua/markdown_toc.lua).
-- Run from vim/: nvim --headless -u NONE -i NONE -n -l tests/markdown_toc.lua
--
-- Covers: TOC buffer creation/naming/listing, entry rendering (indentation,
-- fenced-code skipping), <CR> jumping, statusline text, live updates, large
-- scans/cancellation, open_auto width rules, the initial-width cap (a third
-- of the terminal), and the only-TOC-windows quit rule.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
local toc = require("markdown_toc")

local passed, failed = 0, {}
local function check(name, cond, extra)
  if cond then
    passed = passed + 1
  else
    failed[#failed + 1] = name .. (extra and (" | " .. tostring(extra)) or "")
  end
end

local tmpdir = "/tmp/opencode/toc_tests"
vim.fn.delete(tmpdir, "rf") -- leftovers from an aborted run
vim.fn.mkdir(tmpdir, "p")
vim.o.columns = 120 -- set BEFORE any window layout exists (no UI reflow headlessly)
vim.g.markdown_toc_debounce = 50

local function md_lines()
  return {
    "# Title",
    "intro text",
    "```lua",
    "## not a heading (in fence)",
    "```",
    "## First",
    "body",
    "### Nested",
    "deep",
    "## Second",
  }
end

-- buffer whose DISPLAY name (basename) starts with "toc:"
local function find_toc_buffer()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":t")
    if name:match("^toc:") then return b end
  end
end

-- -- basic open: buffer, name, listing, content, statusline -------------------
vim.cmd("enew!")
vim.bo.filetype = "markdown"
vim.api.nvim_buf_set_lines(0, 0, -1, true, md_lines())
vim.cmd("write " .. tmpdir .. "/doc.md")
local mdwin = vim.api.nvim_get_current_win()
local md_buf = vim.api.nvim_get_current_buf()
vim.wo.number, vim.wo.relativenumber = true, true
local statusline_before = vim.go.statusline
toc.open()

local tb = find_toc_buffer()
check("open: TOC buffer created", tb ~= nil)
check("open: TOC buffer listed", tb and vim.bo[tb].buflisted)
check("open: named after the source file",
  tb and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(tb), ":t") == "toc:doc.md",
  tb and vim.api.nvim_buf_get_name(tb))
local win = tb and vim.fn.bufwinid(tb)
check("open: TOC window visible", win ~= nil and win ~= -1)
check("open: TOC is left of the source", vim.api.nvim_win_get_position(win)[2]
  < vim.api.nvim_win_get_position(mdwin)[2])
check("open: TOC has no line numbers", not vim.wo[win].number and not vim.wo[win].relativenumber)
check("open: source line numbers unchanged", vim.wo[mdwin].number and vim.wo[mdwin].relativenumber)
check("open: global statusline unchanged", vim.go.statusline == statusline_before)
if tb then
  local content = vim.api.nvim_buf_get_lines(tb, 0, -1, false)
  check("render: h1 unindented", content[1] == "Title", content[1])
  check("render: h2 indented one step", content[2] == "  First", content[2])
  check("render: h3 indented two steps", content[3] == "    Nested", content[3])
  check("render: fenced-code heading skipped", #content == 4, tostring(#content))
  check("render: last entry", content[4] == "  Second", content[4])
  vim.api.nvim_set_current_win(win)
  -- statusline.lua renders TOC info for windows showing a TOC buffer
  local sl = require("statusline")
  vim.g.statusline_winid = win
  local format = sl.statusline()
  local rendered = vim.api.nvim_eval_statusline(format, { winid = win, maxwidth = 80 }).str
  vim.g.statusline_winid = nil
  check("statusline: shows the toc buffer name once",
    rendered:match("^ toc:doc%.md") ~= nil
      and rendered:match("TOC: ") == nil, rendered)
  local narrow = vim.api.nvim_eval_statusline(format, { winid = win, maxwidth = 12 }).str
  check("statusline: TOC label survives truncation", narrow:match("^ toc:") ~= nil, narrow)
end

-- -- <CR> jumps to the heading in the markdown buffer -------------------------
-- navigate: jump to entry 3 ("Nested", source line 8)
if tb and win and win ~= -1 then
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { 3, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mx", false)
  vim.wait(1000, function() return vim.api.nvim_get_current_win() == mdwin end)
  local cur = vim.api.nvim_win_get_cursor(0)
  check("jump: focus moves to the markdown window",
    vim.api.nvim_win_get_buf(0) == vim.fn.bufnr(tmpdir .. "/doc.md"))
  check("jump: lands on the heading line", cur[1] == 8, tostring(cur[1]))
  check("jump: TOC window still open", vim.fn.bufwinid(tb) ~= -1)
end

-- -- rebuild on save ----------------------------------------------------------
if tb then
  vim.api.nvim_buf_set_lines(md_buf, -1, -1, true, { "## Appended" })
  vim.api.nvim_buf_call(md_buf, function() vim.cmd("silent write") end)
  local content = vim.api.nvim_buf_get_lines(tb, 0, -1, false)
  check("refresh: TOC rebuilt on BufWritePost", content[5] == "  Appended",
    table.concat(content, "|"))
  check("refresh: window refit", vim.api.nvim_win_get_width(
    vim.fn.bufwinid(tb)) >= vim.fn.strdisplaywidth("    Nested") + 3)
end

-- Live changes (including API edits) need no write or synthetic TextChanged event.
local function first_entry(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
end
vim.api.nvim_buf_set_lines(md_buf, 0, 1, false, { "# Unsaved" })
check("live: debounced, not rebuilt inside the edit", first_entry(tb) == "Title")
check("live: unsaved heading updated", vim.wait(2000, function()
  return first_entry(tb) == "Unsaved"
end))
check("live: source remains unsaved and focused",
  vim.bo[md_buf].modified and vim.api.nvim_get_current_win() == mdwin)
local tick = vim.api.nvim_buf_get_changedtick(tb)
vim.api.nvim_buf_set_lines(md_buf, 0, 1, false, { "# Superseded" })
vim.api.nvim_buf_set_lines(md_buf, 0, 1, false, { "# Latest" })
check("live: rapid changes publish only the latest snapshot", vim.wait(2000, function()
  return first_entry(tb) == "Latest"
end) and vim.api.nvim_buf_get_changedtick(tb) == tick + 1)
vim.api.nvim_buf_set_lines(md_buf, 0, -1, false, { "plain text" })
check("live: removing all headings shows a hint", vim.wait(2000, function()
  return first_entry(tb) == "(no headings found)"
end))
vim.api.nvim_buf_set_lines(md_buf, 0, -1, false, { "" })
vim.cmd("only")
toc.open_auto()
tb = find_toc_buffer()
check("empty: auto-opened with a hint", tb and first_entry(tb) == "(no headings found)")
check("empty: source keeps focus", vim.api.nvim_get_current_win() == mdwin)

-- -- open_auto width rules -----------------------------------------------------
-- a second markdown file for the auto tests
vim.cmd("enew!")
vim.bo.filetype = "markdown"
vim.api.nvim_buf_set_lines(0, 0, -1, true, md_lines())
vim.cmd("write " .. tmpdir .. "/doc2.md")
vim.cmd("edit " .. tmpdir .. "/doc2.md")
vim.cmd("only") -- close everything except the markdown window

vim.o.columns = 70 -- too small even for the minimum TOC
toc.open_auto()
check("auto: skipped on a narrow terminal", #vim.api.nvim_list_wins() == 1
  and find_toc_buffer() == nil)

vim.o.columns = 120 -- fits: minimum TOC (20) + 80 text + gutter
toc.open_auto()
local tb2 = find_toc_buffer()
check("auto: opened at 120 columns", tb2 ~= nil
  and vim.fn.bufwinid(tb2) ~= -1
  and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(tb2), ":t") == "toc:doc2.md",
  tb2 and vim.api.nvim_buf_get_name(tb2))
check("auto: cursor returned to the markdown buffer",
  vim.bo[vim.api.nvim_win_get_buf(0)].filetype == "markdown")
local md_win = vim.api.nvim_get_current_win()
check("auto: markdown window keeps >= 80 text columns",
  vim.api.nvim_win_get_width(md_win) - vim.fn.getwininfo(md_win)[1].textoff >= 80,
  tostring(md_win ~= -1 and vim.api.nvim_win_get_width(md_win)))

-- A very long heading must not open a huge sidebar: the initial width is
-- capped at a third of the terminal (resize manually to go wider).
vim.o.columns = 200
vim.cmd("only")
vim.api.nvim_win_set_width(md_win, vim.o.columns) -- vsplit would halve it otherwise
vim.api.nvim_buf_set_lines(0, -1, -1, true, { "## " .. ("x"):rep(160) })
toc.open_auto()
local tb3 = find_toc_buffer()
local third = math.floor(200 * 1 / 3)
check("cap: long heading opens within a third of the terminal", tb3 ~= nil
  and vim.api.nvim_win_get_width(vim.fn.bufwinid(tb3)) <= third,
  tb3 and tostring(vim.api.nvim_win_get_width(vim.fn.bufwinid(tb3))))
check("cap: source still keeps >= 80 text columns",
  vim.api.nvim_win_get_width(md_win) - vim.fn.getwininfo(md_win)[1].textoff >= 80)
-- and a live republish shrinks back under the cap when the entry goes away
vim.api.nvim_buf_set_lines(0, -2, -1, true, { "## short tail" })
check("cap: refit shrinks when the long entry goes", vim.wait(2000, function()
  local w = vim.fn.bufwinid(tb3)
  return w ~= -1 and vim.api.nvim_buf_get_lines(tb3, -2, -1, false)[1] == "  short tail"
    and vim.api.nvim_win_get_width(w) < third
end))
tb2 = tb3 -- the following large-file tests use the live TOC of this source

-- More than 20,000 lines still update live, with fence state across batches.
local source = vim.api.nvim_get_current_buf()
local big = {}
for i = 1, 25010 do big[i] = "body" end
big[1], big[499], big[500] = "# Large", "````lua", "## hidden"
big[501], big[750], big[1001] = "```", "## also hidden", "````"
big[#big] = "## Last"
local get_lines = vim.api.nvim_buf_get_lines
local reads, max_read, heartbeat, yielded = 0, 0, false, false
vim.api.nvim_buf_get_lines = function(buf, first, last, strict)
  if buf == source then
    reads = reads + 1
    max_read = math.max(max_read, last - first)
    if reads == 1 then vim.schedule(function() heartbeat = true end) end
    if reads > 1 and heartbeat then yielded = true end
  end
  return get_lines(buf, first, last, strict)
end
vim.api.nvim_buf_set_lines(source, 0, -1, false, big)
local updated = vim.wait(3000, function() return first_entry(tb2) == "Large" end)
vim.api.nvim_buf_get_lines = get_lines
check("large: live update without saving", updated)
check("large: bounded reads yield to the event loop", reads > 1 and max_read <= 500 and yielded)
check("large: fenced headings skipped across scan batches", vim.deep_equal(
  get_lines(tb2, 0, -1, false), { "Large", "  Last" }))

-- Interrupt an in-progress scan with another edit: its partial result must not publish.
tick = vim.api.nvim_buf_get_changedtick(tb2)
local interrupted = false
vim.api.nvim_buf_get_lines = function(buf, first, last, strict)
  if buf == source and not interrupted then
    interrupted = true
    vim.schedule(function()
      vim.api.nvim_buf_set_lines(source, 0, -1, false, { "# Replacement" })
    end)
  end
  return get_lines(buf, first, last, strict)
end
big[1] = "# Obsolete"
vim.api.nvim_buf_set_lines(source, 0, -1, false, big)
updated = vim.wait(3000, function() return first_entry(tb2) == "Replacement" end)
vim.api.nvim_buf_get_lines = get_lines
check("large: stale scan discarded after another edit", updated
  and interrupted and vim.api.nvim_buf_get_changedtick(tb2) == tick + 1)

-- -- only-toc-windows condition ------------------------------------------------
-- every window shows a TOC -> true
vim.api.nvim_set_current_win(md_win)
vim.cmd("close") -- close the markdown window; TOC2 remains
check("quit-rule: single TOC window left", toc._only_toc_windows() == true)
-- a plain window alongside -> false
vim.cmd("vnew") -- new window with an empty, non-TOC buffer
check("quit-rule: normal buffer present", toc._only_toc_windows() == false)
vim.cmd("close")
check("quit-rule: back to only the TOC", toc._only_toc_windows() == true)

-- -- heading keybindings inside the TOC buffer --------------------------------
local function drive(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "mx", false)
  vim.wait(2000, function() return vim.fn.mode() == "n" end)
  pcall(vim.cmd, "stopinsert")
end

local function source_line(buf, lnum)
  return vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
end

vim.cmd("enew!")
vim.bo.filetype = "markdown"
vim.api.nvim_buf_set_lines(0, 0, -1, true, {
  "# Top", "body", "## First", "body", "### Nested", "body", "## Second",
})
vim.cmd("write " .. tmpdir .. "/actions.md")
local act_md_win, act_md_buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
toc.open()
local act_toc = vim.api.nvim_get_current_buf()
local act_toc_win = vim.api.nvim_get_current_win()
check("keys: opened TOC for the action test",
  act_toc ~= act_md_buf and act_md_win ~= act_toc_win
    and vim.fn.fnamemodify(vim.api.nvim_buf_get_name(act_toc), ":t") == "toc:actions.md")

vim.api.nvim_set_current_win(act_toc_win)
vim.api.nvim_win_set_cursor(act_toc_win, { 2, 0 })
drive("<S-Right>")
check("keys: normal <S-Right> demotes source heading", vim.wait(1000, function()
  return source_line(act_md_buf, 3) == "### First"
end), source_line(act_md_buf, 3))
check("keys: TOC refreshes and keeps its cursor row", vim.wait(1500, function()
  return vim.api.nvim_buf_get_lines(act_toc, 1, 2, false)[1] == "    First"
end) and vim.api.nvim_win_get_cursor(act_toc_win)[1] == 2,
  vim.api.nvim_buf_get_lines(act_toc, 1, 2, false)[1])

drive("<S-Left>")
check("keys: normal <S-Left> promotes source heading", vim.wait(1000, function()
  return source_line(act_md_buf, 3) == "## First"
end), source_line(act_md_buf, 3))

vim.api.nvim_win_set_cursor(act_toc_win, { 2, 0 })
drive("Vj<S-Right><Esc>")
check("keys: visual <S-Right> demotes every selected source heading", vim.wait(1000, function()
  return source_line(act_md_buf, 3) == "### First"
    and source_line(act_md_buf, 5) == "#### Nested"
end), source_line(act_md_buf, 3) .. " / " .. source_line(act_md_buf, 5))
check("keys: visual shift leaves unselected headings alone",
  source_line(act_md_buf, 1) == "# Top" and source_line(act_md_buf, 7) == "## Second")

vim.api.nvim_win_set_cursor(act_toc_win, { 2, 0 })
drive("Vj<S-Left><Esc>")
check("keys: visual <S-Left> promotes every selected source heading", vim.wait(1000, function()
  return source_line(act_md_buf, 3) == "## First"
    and source_line(act_md_buf, 5) == "### Nested"
end), source_line(act_md_buf, 3) .. " / " .. source_line(act_md_buf, 5))

local function sync_source(lines, toc_lines)
  vim.api.nvim_buf_set_lines(act_md_buf, 0, -1, false, lines)
  return vim.wait(1500, function()
    return vim.deep_equal(vim.api.nvim_buf_get_lines(act_toc, 0, -1, false), toc_lines)
  end)
end

local function focus_toc(row)
  vim.api.nvim_set_current_win(act_toc_win)
  vim.api.nvim_win_set_cursor(act_toc_win, { row, 0 })
end

local function buf_lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

-- -- <S-Down> inserts at the end of the current section ----------------------
check("keys: reset source synced back to TOC", sync_source(
  { "## Section", "body", "more", "## Next", "tail" }, { "  Section", "  Next" }))
focus_toc(1)
drive("<S-Down>New Title<Esc>")
check("keys: <S-Down> inserts right above the next heading",
  vim.deep_equal(buf_lines(act_md_buf),
    { "## Section", "body", "more", "", "## New Title", "## Next", "tail" }),
  table.concat(buf_lines(act_md_buf), "|"))
check("keys: <S-Down> leaves focus in the markdown window",
  vim.api.nvim_get_current_win() == act_md_win and vim.api.nvim_get_current_buf() == act_md_buf)
check("keys: <S-Down> cursor sits on the new heading",
  vim.api.nvim_win_get_cursor(act_md_win)[1] == 5)

check("keys: reset source for last-heading test", sync_source(
  { "## Last", "body" }, { "  Last" }))
focus_toc(1)
drive("<S-Down>Tail Heading<Esc>")
check("keys: <S-Down> on last heading inserts at end of file",
  vim.deep_equal(buf_lines(act_md_buf),
    { "## Last", "body", "", "## Tail Heading" }),
  table.concat(buf_lines(act_md_buf), "|"))
check("keys: <S-Down> EOF cursor sits on the new heading",
  vim.api.nvim_win_get_cursor(act_md_win)[1] == 4)

local section_md = {
  "## Alpha", "alpha body", "", "### Alpha child", "child body",
  "## Beta", "beta body", "## Gamma", "gamma body",
}
local section_toc = { "  Alpha", "    Alpha child", "  Beta", "  Gamma" }

-- -- yank/delete/change operations and registers -----------------------------
vim.fn.setreg('"', "")
vim.fn.setreg("0", "")
check("ops: reset source for yank test", sync_source(section_md, section_toc))
focus_toc(2)
drive("yy")
check("ops: yy yanks the whole section, not just the heading",
  vim.fn.getreg('"') == "### Alpha child\nchild body\n"
    and vim.fn.getreg("0") == "### Alpha child\nchild body\n"
    and vim.fn.getregtype('"') == "V",
  vim.inspect(vim.fn.getreg('"')))
check("ops: yank leaves the markdown untouched",
  vim.deep_equal(buf_lines(act_md_buf), section_md))

focus_toc(3)
drive('"aY')
check("ops: named yank register stores the section",
  vim.fn.getreg("a") == "## Beta\nbeta body\n"
    and vim.fn.getreg('"') == "## Beta\nbeta body\n",
  vim.inspect(vim.fn.getreg("a")))

check("ops: reset source for cc", sync_source(section_md, section_toc))
focus_toc(3)
drive("ccBeta Two<Esc>")
check("ops: cc keeps the # prefix and changes the heading",
  buf_lines(act_md_buf)[6] == "## Beta Two"
    and buf_lines(act_md_buf)[7] == "beta body"
    and buf_lines(act_md_buf)[1] == "## Alpha",
  table.concat(buf_lines(act_md_buf), "|"))
check("ops: cc focuses the markdown heading in insert/typing position",
  vim.api.nvim_get_current_win() == act_md_win
    and vim.api.nvim_win_get_cursor(act_md_win)[1] == 6)

vim.fn.setreg("b", "")
vim.fn.setreg('"', "")
vim.fn.setreg("1", "")
check("ops: reset source for dd", sync_source(section_md, section_toc))
focus_toc(2)
drive('"bdd')
check("ops: dd deletes the heading and its body until the next heading",
  vim.deep_equal(buf_lines(act_md_buf), {
    "## Alpha", "alpha body", "", "## Beta", "beta body", "## Gamma", "gamma body",
  }), table.concat(buf_lines(act_md_buf), "|"))
check("ops: dd stores deleted section in named/unnamed/numbered registers",
  vim.fn.getreg("b") == "### Alpha child\nchild body\n"
    and vim.fn.getreg('"') == "### Alpha child\nchild body\n"
    and vim.fn.getreg("1") == "### Alpha child\nchild body\n",
  vim.inspect(vim.fn.getreg("b")))
check("ops: dd stays in the TOC and refreshes entries", vim.wait(1500, function()
  return vim.deep_equal(buf_lines(act_toc), { "  Alpha", "  Beta", "  Gamma" })
end) and vim.api.nvim_get_current_win() == act_toc_win)

-- black-hole register must not disturb the unnamed register
check("ops: reset source for blackhole delete", sync_source(section_md, section_toc))
vim.fn.setreg('"', "keep me\n", "l")
focus_toc(2)
drive('"_dd')
check("ops: blackhole delete leaves unnamed register untouched",
  vim.fn.getreg('"') == "keep me\n")

-- -- visual-mode yank/delete/change -------------------------------------------
vim.fn.setreg('"', "")
check("ops: reset source for visual yank", sync_source(section_md, section_toc))
focus_toc(1)
drive("VjY")
local expected_yank = table.concat({
  "## Alpha", "alpha body", "", "### Alpha child", "child body", "",
}, "\n")
check("ops: visual Y yanks selected headings plus their bodies",
  vim.fn.getreg('"') == expected_yank,
  vim.inspect(vim.fn.getreg('"')))
check("ops: visual yank leaves source intact and exits visual",
  vim.deep_equal(buf_lines(act_md_buf), section_md) and vim.fn.mode() == "n")

vim.fn.setreg('"', "")
focus_toc(3)
drive("Vy")
check("ops: visual y yanks selected section",
  vim.fn.getreg('"') == "## Beta\nbeta body\n"
    and vim.fn.mode() == "n",
  vim.inspect(vim.fn.getreg('"')))

vim.fn.setreg('"', "")
check("ops: reset source for visual delete", sync_source(section_md, section_toc))
focus_toc(1)
drive("Vjd")
check("ops: visual d deletes selected heading sections including bodies",
  vim.deep_equal(buf_lines(act_md_buf), {
    "## Beta", "beta body", "## Gamma", "gamma body",
  }), table.concat(buf_lines(act_md_buf), "|"))
check("ops: visual d fills register and exits visual",
  vim.fn.getreg('"') == expected_yank and vim.fn.mode() == "n",
  vim.inspect(vim.fn.getreg('"')))

check("ops: reset source for visual change", sync_source(section_md, section_toc))
focus_toc(1)
drive("VjcFirst<Esc>")
check("ops: visual c keeps selected # prefixes, drops bodies, types title",
  vim.deep_equal(buf_lines(act_md_buf), {
    "## First", "### ", "## Beta", "beta body", "## Gamma", "gamma body",
  }), table.concat(buf_lines(act_md_buf), "|"))
check("ops: visual c focuses markdown insert on first heading",
  vim.api.nvim_get_current_win() == act_md_win
    and vim.api.nvim_win_get_cursor(act_md_win)[1] == 1)

-- -- <C-w>= style equalization preserves TOC width ----------------------------
vim.o.columns = 160
vim.api.nvim_set_current_win(act_md_win)
vim.cmd("vsplit")
local other_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_width(act_toc_win, 31)
vim.api.nvim_win_set_width(act_md_win, 70)
local before_toc = vim.api.nvim_win_get_width(act_toc_win)
local before_other = vim.api.nvim_win_get_width(other_win)
local before_md = vim.api.nvim_win_get_width(act_md_win)
toc.equalize_windows()
local w_toc = vim.api.nvim_win_get_width(act_toc_win)
local w_md = vim.api.nvim_win_get_width(act_md_win)
local w_other = vim.api.nvim_win_get_width(other_win)
check("equalize: setup had unequal non-TOC widths",
  math.abs(before_md - before_other) > 1 and before_toc > 0,
  string.format("%d/%d/%d", before_toc, before_md, before_other))
check("equalize: TOC keeps its width", math.abs(w_toc - before_toc) <= 1,
  string.format("%d -> %d", before_toc, w_toc))
check("equalize: remaining windows are equalized",
  math.abs(w_md - w_other) <= 1,
  string.format("%d/%d", w_md, w_other))
check("equalize: TOC winfixwidth is restored",
  vim.wo[act_toc_win].winfixwidth == false)

io.write(("markdown_toc: %d passed, %d failed\n"):format(passed, #failed))
for _, f in ipairs(failed) do io.write("  FAIL " .. f .. "\n") end
if #failed > 0 then os.exit(1) end
