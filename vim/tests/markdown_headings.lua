-- Markdown heading helper tests (lua/markdown.lua).
-- Run from vim/: nvim --headless -u NONE -i NONE -n -l tests/markdown_headings.lua
--
-- Covers: bare ATX headings ("###" with no space/text) count as headings and
-- shift with the cursor kept at end-of-line, the double-empty-line rule of
-- insert_heading_below, insert-position preservation (normal + insert mode),
-- and level clamping at 1..6.
--
-- NOTE on mode: `nvim -l` scripts cannot hold insert mode across feedkeys
-- calls, so mode-sensitive behaviour is driven through complete key sequences
-- fed to buffer-local maps (the real mapping flow) and asserted afterwards.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
local md = require("markdown")

local passed, failed = 0, {}
local function check(name, cond, extra)
  if cond then
    passed = passed + 1
  else
    failed[#failed + 1] = name .. (extra and (" | " .. tostring(extra)) or "")
  end
end

-- fresh scratch buffer with `lines`, cursor on `cursor` (1-based)
local function setup(lines, cursor)
  pcall(vim.cmd, "stopinsert")
  vim.cmd("enew!")
  vim.bo.filetype = "markdown"
  vim.api.nvim_buf_set_lines(0, 0, -1, true, lines)
  vim.api.nvim_win_set_cursor(0, { cursor, #(lines[cursor] or "") })
end

local function lines()
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

-- buffer-local maps used as test drivers (<F2>/<F3> behave like <S-Right>/<S-Down>)
vim.keymap.set("i", "<F2>", function() md.shift_heading(1) end)
vim.keymap.set("i", "<F3>", function() md.insert_heading_below() end)
vim.keymap.set("n", "<F3>", function() md.insert_heading_below() end)

-- feed a full key sequence, pump the event loop until it finished (the
-- sequence must end in normal mode, e.g. "...<Esc>")
local function drive(seq)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(seq, true, false, true), "mx", false)
  vim.wait(2000, function() return vim.fn.mode() == "n" end)
  pcall(vim.cmd, "stopinsert")
end

-- -- bare headings shift, cursor at end of line stays at end of line ----------
setup({ "intro", "", "###" }, 3)
md.shift_heading(1)
check("bare heading demoted keeps bare form", lines()[3] == "####", lines()[3])
local cur = vim.api.nvim_win_get_cursor(0)
check("normal-mode EOL cursor stays at EOL", cur[1] == 3 and cur[2] == 3,
  string.format("L%d C%d", cur[1], cur[2]))

-- insert mode at end of line (the real <S-Right> usage): after the shift,
-- typing must continue after the last hash
setup({ "intro", "", "###" }, 3)
drive("GA<F2>ZZ<Esc>")
check("insert-mode EOL: shift then typing lands after the hashes",
  vim.fn.getline(3) == "####ZZ", vim.fn.getline(3))

setup({ "###" }, 1)
md.shift_heading(-1)
check("bare heading promoted keeps bare form", lines()[1] == "##", lines()[1])

-- -- bare heading is found from below (used to fall through to a previous one)
setup({ "## old", "text", "", "###", "more" }, 5)
md.shift_heading(1)
check("bare heading found from a line below", lines()[4] == "####", lines()[4])
check("heading above untouched", lines()[1] == "## old", lines()[1])

-- -- titled heading still shifts as before, cursor inside the hash run stays
setup({ "### title here" }, 1)
vim.api.nvim_win_set_cursor(0, { 1, 1 }) -- on the middle hash
md.shift_heading(1)
check("titled heading demoted", lines()[1] == "#### title here", lines()[1])
cur = vim.api.nvim_win_get_cursor(0)
check("cursor inside hashes stays at col 1", cur[1] == 1 and cur[2] == 1,
  string.format("L%d C%d", cur[1], cur[2]))

-- -- titled heading, insert-mode EOL: typing continues at the end -------------
setup({ "### title" }, 1)
drive("GA<F2>here<Esc>")
check("titled heading, insert EOL typing", vim.fn.getline(1) == "#### titlehere",
  vim.fn.getline(1))

-- -- clamping at level 1 and 6 ------------------------------------------------
setup({ "# top" }, 1)
md.shift_heading(-1)
check("level 1 not promoted", lines()[1] == "# top", lines()[1])

setup({ "###### deep" }, 1)
md.shift_heading(1)
check("level 6 not demoted", lines()[1] == "###### deep", lines()[1])

setup({ "######" }, 1)
md.shift_heading(1)
check("bare level 6 not demoted", lines()[1] == "######", lines()[1])

-- -- no heading anywhere: silent no-op ----------------------------------------
setup({ "just text", "more text" }, 1)
md.shift_heading(1)
check("no heading: no-op", lines()[1] == "just text" and lines()[2] == "more text")

-- -- insert_heading_below: inherits level across blank lines -------------------
setup({ "## section", "body", "", "body2" }, 2)
drive("<F3><Esc>")
check("single empty above: heading inserted below", #lines() == 5
  and lines()[3] == "## ", table.concat(lines(), "|"))

-- -- on an empty line following an empty line the heading replaces that line --
setup({ "## section", "", "" }, 3)
drive("<F3>Sub<Esc>")
check("double-empty: heading replaces the cursor line",
  #lines() == 3 and lines()[3] == "## Sub", table.concat(lines(), "|"))
cur = vim.api.nvim_win_get_cursor(0)
check("double-empty: cursor on the new heading", cur[1] == 3,
  string.format("L%d C%d", cur[1], cur[2]))

-- -- insert mode on a double-empty line: same rule, typing after the hashes ----
setup({ "## section", "", "" }, 3)
drive("GA<F3>Sub<Esc>")
check("double-empty insert: heading replaces the cursor line",
  #lines() == 3 and lines()[3] == "## Sub", table.concat(lines(), "|"))

-- -- bare heading above gives its level to the new heading ---------------------
setup({ "###", "", "" }, 3)
drive("<F3><Esc>")
check("bare heading level inherited", #lines() == 3 and lines()[3] == "### ",
  table.concat(lines(), "|"))

-- -- no heading anywhere: level 1 ----------------------------------------------
setup({ "plain text", "", "" }, 3)
drive("<F3><Esc>")
check("no heading above: level 1", #lines() == 3 and lines()[3] == "# ",
  table.concat(lines(), "|"))

-- -- normal-mode S-Down on a non-empty line: heading below, typing after space -
setup({ "## section", "body" }, 2)
drive("<F3>Title<Esc>")
check("normal mode: typed title lands after the space", lines()[3] == "## Title",
  table.concat(lines(), "|"))

-- the real config permits virtual cursor positions past EOL
vim.o.virtualedit = "all"
setup({ "## section", "", "" }, 3)
drive("<F3>Title<Esc>")
check("virtualedit: double-empty heading has no extra space",
  #lines() == 3 and lines()[3] == "## Title", table.concat(lines(), "|"))
setup({ "## section", "body" }, 2)
drive("<F3>Title<Esc>")
check("virtualedit: heading below has no extra space", lines()[3] == "## Title",
  table.concat(lines(), "|"))

io.write(("markdown_headings: %d passed, %d failed\n"):format(passed, #failed))
for _, f in ipairs(failed) do io.write("  FAIL " .. f .. "\n") end
if #failed > 0 then os.exit(1) end
