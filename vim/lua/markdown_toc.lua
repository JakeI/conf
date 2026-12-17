-- markdown_toc.lua – buffer-based markdown TOC sidebar.
--
-- Replaces vim-markdown's location-list TOC for <leader>nt: the TOC is a real
-- (scratch, listed) buffer named "toc:<file>.md" in a left-hand vsplit, so it
-- shows up properly in the tabline and buffer pickers, has its own statusline
-- ("TOC: <file>"), and can be told to quit vim when it is the last window left.
--
--   M.open()              open/focus the TOC for the current markdown buffer
--                         (focus stays in the TOC, cursor on the current entry)
--   M.open_auto()         startup variant: refuses when the terminal is too
--                         small for an 80-column markdown window, and returns
--                         the cursor to the markdown buffer
--
-- TOC content is rebuilt on open, on <leader>nt again, on BufWritePost of
-- the source buffer, and debounced on buffer edits (including undo and API
-- edits; delay vim.g.markdown_toc_debounce ms, default 250). Large scans yield
-- between batches rather than blocking the editor or falling back to saves.
local M = {}

local MIN_WIDTH = 20   -- never narrower than this
local KEEP_TEXT = 80   -- text columns, excluding the number/sign/fold gutters
local MAX_RATIO = 1 / 3 -- initial width at most this fraction of the terminal
local SCAN_LINES = 500 -- maximum source lines scanned in one event-loop turn

-- TOC buffer -> source, rendered lines/line numbers, debounce timer and scan generation
local meta = {}

local function notify(msg)
  vim.notify("MarkdownToc: " .. msg, vim.log.levels.WARN)
end

-- ---------------------------------------------------------------------------
-- heading extraction (ATX only, like lua/markdown.lua; skips fenced blocks)
-- ---------------------------------------------------------------------------
-- Carry fence state across batches, and render headings as they are found.
local function scan_lines(scan, lines, offset)
  for i, line in ipairs(lines) do
    local opener = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if opener then
      local char = opener:sub(1, 1)
      if scan.fence == nil then
        scan.fence, scan.fence_length = char, #opener
      elseif scan.fence == char and #opener >= scan.fence_length
          and line:match("^%s*" .. char .. "+%s*$") then
        scan.fence = nil
      end
    elseif scan.fence == nil then
      local hashes, text = line:match("^(#+)%s+(%S.-)%s*$")
      local level = hashes and #hashes or nil
      if level and level <= 6 then
        local rendered = string.rep("  ", level - 1) .. text
        scan.lines[#scan.lines + 1] = rendered
        scan.lnums[#scan.lnums + 1] = offset + i
        scan.width = math.max(scan.width, vim.fn.strdisplaywidth(rendered))
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- unique scratch buffer name: "toc:<basename>", disambiguated by parent dir
-- ---------------------------------------------------------------------------
local function toc_name(source)
  local path = vim.api.nvim_buf_get_name(source)
  local base = path:match("[^/]+$") or path
  local candidates = { "toc:" .. base }
  local dir = path:match("(.*/)[^/]+/?$") or ""
  local parts = {}
  for p in dir:gmatch("([^/]+)/") do parts[#parts + 1] = p end
  for i = #parts, 1, -1 do
    candidates[#candidates + 1] = "toc:" .. parts[i] .. ":" .. base
  end
  for _, name in ipairs(candidates) do
    -- bufnr resolves the name the same way nvim_buf_set_name will
    if vim.fn.bufnr(name) == -1 then return name end
  end
  return "toc:" .. vim.fn.fnamemodify(path, ":p") -- last resort (contains /)
end

-- ---------------------------------------------------------------------------
-- window helpers
-- ---------------------------------------------------------------------------
local function window_showing(buf)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
end

local function source_window(source)
  return window_showing(source)
end

local function source_gutter(source)
  local win = source_window(source)
  return win and vim.fn.getwininfo(win)[1].textoff or 0
end

-- Autofit to the longest entry, but never wider than a third of the terminal:
-- long headings must not open a huge sidebar (resize manually to go wider).
local function fit_width(width, source, win)
  local want = width + vim.fn.getwininfo(win)[1].textoff + 1
  local keep = math.max(0, vim.o.columns - KEEP_TEXT - source_gutter(source) - 1)
  local third = math.max(0, math.floor(vim.o.columns * MAX_RATIO))
  return math.max(MIN_WIDTH, math.min(want, keep, third))
end

-- focus the TOC cursor on the entry of the heading at/above the source cursor
local function sync_cursor(toc)
  local m, win = meta[toc], window_showing(toc)
  if not m or not win then return end
  local swin = source_window(m.source)
  if not swin then return end -- source not on screen: no meaningful position
  local cur = vim.api.nvim_win_get_cursor(swin)
  local best = 1
  for i, lnum in ipairs(m.lnums) do
    if lnum <= cur[1] then best = i end
  end
  vim.api.nvim_win_set_cursor(win, { best, 0 })
end

local function cancel_refresh(m)
  m.generation = (m.generation or 0) + 1
  if m.timer then m.timer:stop() end
end

-- Only publish a complete, current snapshot. Body-only edits can move heading
-- line numbers without changing the TOC text: don't rewrite or resize in that case.
local function publish(toc, m, scan, sync)
  local lines = #scan.lines > 0 and scan.lines or { "(no headings found)" }
  if not vim.deep_equal(lines, m.lines) then
    vim.bo[toc].modifiable = true
    vim.api.nvim_buf_set_lines(toc, 0, -1, false, lines)
    vim.bo[toc].modifiable = false
    m.lines = lines
  end
  m.lnums = scan.lnums
  local win = window_showing(toc)
  if win then
    local width = fit_width(scan.width, m.source, win)
    if vim.api.nvim_win_get_width(win) ~= width then vim.api.nvim_win_set_width(win, width) end
    if sync then sync_cursor(toc) end
  end
end

-- Rebuild in bounded batches. Edits or sidebar teardown invalidate unfinished
-- scans, so stale callbacks can never replace newer contents.
local function refresh(toc, sync)
  local m = meta[toc]
  if not m or not vim.api.nvim_buf_is_loaded(m.source) then return end
  cancel_refresh(m)
  local generation = m.generation
  local tick = vim.api.nvim_buf_get_changedtick(m.source)
  local total, offset = vim.api.nvim_buf_line_count(m.source), 0
  local scan = { lines = {}, lnums = {}, width = 0 }
  local function step()
    if meta[toc] ~= m or m.generation ~= generation
        or not vim.api.nvim_buf_is_valid(toc) or not vim.api.nvim_buf_is_loaded(m.source)
        or vim.api.nvim_buf_get_changedtick(m.source) ~= tick then return end
    local last = math.min(offset + SCAN_LINES, total)
    scan_lines(scan, vim.api.nvim_buf_get_lines(m.source, offset, last, false), offset)
    offset = last
    if offset < total then
      vim.schedule(step)
    else
      publish(toc, m, scan, sync)
    end
  end
  step()
end

local function schedule_live_refresh(toc)
  local m = meta[toc]
  if not m then return end
  cancel_refresh(m)
  local generation = m.generation
  local delay = math.max(50, tonumber(vim.g.markdown_toc_debounce) or 250)
  if not m.timer then m.timer = assert(vim.uv.new_timer()) end
  m.timer:start(delay, 0, vim.schedule_wrap(function()
    if meta[toc] == m and m.generation == generation then
      -- edits made from the TOC itself must not move its cursor to the
      -- source window's (unchanged) heading
      local win = window_showing(toc)
      refresh(toc, not win or vim.api.nvim_get_current_win() ~= win)
    end
  end))
end

local function watch_source(toc)
  local m = meta[toc]
  if m.attached then return end
  m.attached = vim.api.nvim_buf_attach(m.source, false, {
    on_lines = function()
      if meta[toc] ~= m then return true end -- detach this listener
      schedule_live_refresh(toc)
    end,
    on_reload = function()
      if meta[toc] ~= m then return true end
      schedule_live_refresh(toc)
    end,
    on_detach = function()
      m.attached = false
      cancel_refresh(m)
    end,
  })
end

-- ---------------------------------------------------------------------------
-- global autocmds (created once)
-- ---------------------------------------------------------------------------
local augroup = vim.api.nvim_create_augroup("MarkdownToc", { clear = true })

-- rebuild after the source file is written
vim.api.nvim_create_autocmd("BufWritePost", {
  group = augroup, pattern = "*.md",
  callback = function(args)
    for toc, m in pairs(meta) do
      if m.source == args.buf and vim.api.nvim_buf_is_valid(toc) then
        -- note: the TOC keeps the name it got at creation (renaming a named
        -- buffer makes nvim keep the old name in a new buffer — junk)
        refresh(toc, true)
      end
    end
  end,
})

-- when the TOC buffer dies, forget it
vim.api.nvim_create_autocmd("BufWipeout", {
  group = augroup,
  callback = function(args)
    local m = meta[args.buf]
    if m then
      cancel_refresh(m)
      if m.timer then m.timer:close() m.timer = nil end
      meta[args.buf] = nil
    end
  end,
})
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = augroup,
  callback = function()
    for _, m in pairs(meta) do
      cancel_refresh(m)
      if m.timer then m.timer:close() m.timer = nil end
    end
  end,
})
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = augroup,
  callback = function(args)
    if not meta[args.buf] then return end
    for _, win in ipairs(vim.fn.win_findbuf(args.buf)) do
      vim.wo[win].number = false
      vim.wo[win].relativenumber = false
    end
  end,
})

-- true when every window on screen shows one of our TOC sidebars
function M._only_toc_windows()
  local wins = vim.api.nvim_list_wins()
  if #wins == 0 then return false end
  for _, win in ipairs(wins) do
    if not vim.api.nvim_win_is_valid(win) then return false end -- mid-teardown
    if meta[vim.api.nvim_win_get_buf(win)] == nil then return false end
  end
  return true
end

-- quit vim when closing a buffer/window leaves only TOC sidebars on screen
-- (QuitPre: :q hides the buffer without unloading it; BufUnload: :bd and kin)
vim.api.nvim_create_autocmd({ "QuitPre", "BufUnload" }, {
  group = augroup,
  callback = function()
    vim.schedule(function()
      -- already exiting (our own quitall re-fires these events): stay out
      if vim.v.exiting ~= nil and vim.v.exiting ~= vim.NIL then return end
      if M._only_toc_windows() then
        vim.cmd("quitall")
      end
    end)
  end,
})

-- ---------------------------------------------------------------------------
-- public API
-- ---------------------------------------------------------------------------
-- focus the markdown window with its cursor on source line `lnum`;
-- creates a vsplit when the source is not on screen
local function focus_source_heading(m, lnum)
  if not vim.api.nvim_buf_is_valid(m.source) then
    notify("the source buffer is gone")
    return
  end
  local swin = source_window(m.source)
  if not swin then
    vim.cmd("vsplit")
    swin = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(swin, m.source)
  end
  vim.api.nvim_set_current_win(swin)
  vim.api.nvim_win_set_cursor(swin, { lnum, 0 })
  return swin
end

-- jump to the heading under the TOC cursor (mapped to <CR> inside the TOC)
local function jump(toc)
  local m = meta[toc]
  local win = window_showing(toc)
  if not m or not win then return end
  local lnum = m.lnums[vim.api.nvim_win_get_cursor(win)[1]]
  if not lnum then return end
  focus_source_heading(m, lnum)
end

-- shift the source headings corresponding to TOC rows first..last
local function shift_toc_rows(toc, first, last, delta)
  local m = meta[toc]
  if not m or first > last then return end
  local md = require("markdown")
  for row = first, last do
    local lnum = m.lnums[row]
    if lnum then md.shift_heading_at(m.source, lnum, delta) end
  end
end

local function shift_toc_current(toc, delta)
  local win = window_showing(toc)
  if not win then return end
  local row = vim.api.nvim_win_get_cursor(win)[1]
  shift_toc_rows(toc, row, row, delta)
end

local function shift_toc_visual(toc, delta)
  local s = vim.fn.getpos("v")
  local e = vim.fn.getpos(".")
  local first, last = s[2], e[2]
  if first > last then first, last = last, first end
  shift_toc_rows(toc, first, last, delta)
end

-- source line range [start, end] (inclusive) covered by TOC rows first..last:
-- each selected heading plus its body until the next heading / end of file
local function section_range(toc, first, last)
  local m = meta[toc]
  if not m or not vim.api.nvim_buf_is_valid(m.source) then return end
  local first_row, last_row
  for row = first, last do
    if m.lnums[row] then
      first_row = first_row or row
      last_row = row
    end
  end
  if not first_row then return end
  local start_lnum = m.lnums[first_row]
  local next_lnum = m.lnums[last_row + 1]
  local total = vim.api.nvim_buf_line_count(m.source)
  local end_lnum = next_lnum and (next_lnum - 1) or total
  if end_lnum < start_lnum then end_lnum = start_lnum end
  return start_lnum, end_lnum, m.source, first_row, last_row
end

local function write_register(reg, lines, yank)
  if reg == "_" then return end
  local target = (reg == nil or reg == "") and '"' or reg
  local value = table.concat(lines, "\n") .. "\n"
  if target:match("^[A-Z]$") then
    local lower = target:lower()
    value = vim.fn.getreg(lower) .. value
    target = lower
  end
  vim.fn.setreg(target, value, "l")
  if target ~= '"' then vim.fn.setreg('"', value, "l") end
  if yank then
    vim.fn.setreg("0", value, "l")
  else
    for i = 9, 2, -1 do
      local prev = vim.fn.getreg(tostring(i - 1))
      if prev ~= "" then
        local kind = vim.fn.getregtype(tostring(i - 1))
        local opt = kind == "v" and "c" or kind == "V" and "l" or nil
        if opt then vim.fn.setreg(tostring(i), prev, opt) end
      end
    end
    vim.fn.setreg("1", value, "l")
  end
end

local function yank_toc_rows(toc, first, last, reg)
  local start_lnum, end_lnum, buf = section_range(toc, first, last)
  if not start_lnum then return end
  write_register(reg, vim.api.nvim_buf_get_lines(buf, start_lnum - 1, end_lnum, false), true)
end

local function delete_toc_rows(toc, first, last, reg)
  local start_lnum, end_lnum, buf = section_range(toc, first, last)
  if not start_lnum then return end
  local lines = vim.api.nvim_buf_get_lines(buf, start_lnum - 1, end_lnum, false)
  write_register(reg, lines, false)
  vim.api.nvim_buf_set_lines(buf, start_lnum - 1, end_lnum, false, {})
end

local function heading_prefix(line)
  return line and line:match("^#+%s+")
end

local function enter_insert_after_prefix(m, lnum, prefix)
  local swin = focus_source_heading(m, lnum)
  if not swin then return end
  vim.api.nvim_win_set_cursor(swin, { lnum, math.max(0, #prefix - 1) })
  vim.api.nvim_feedkeys("a", "in", false)
end

-- remove the current heading's text (keep the # prefix) and start typing
-- the replacement in the markdown buffer
local function change_toc_current(toc)
  local m = meta[toc]
  local win = window_showing(toc)
  if not m or not win then return end
  local lnum = m.lnums[vim.api.nvim_win_get_cursor(win)[1]]
  if not lnum or not vim.api.nvim_buf_is_valid(m.source) then return end
  local line = vim.api.nvim_buf_get_lines(m.source, lnum - 1, lnum, false)[1]
  local prefix = heading_prefix(line)
  if not prefix then return end
  vim.api.nvim_buf_set_lines(m.source, lnum - 1, lnum, true, { prefix })
  enter_insert_after_prefix(m, lnum, prefix)
end

-- visual c: keep each selected heading's # prefix, drop its title and every
-- line up to the heading after the selection, then type the first title
local function change_toc_rows(toc, first, last)
  local start_lnum, end_lnum, buf, first_row, last_row = section_range(toc, first, last)
  if not start_lnum then return end
  local m = meta[toc]
  local prefixes = {}
  for row = first_row, last_row do
    local lnum = m.lnums[row]
    if lnum then
      local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1]
      local prefix = heading_prefix(line)
      if prefix then prefixes[#prefixes + 1] = prefix end
    end
  end
  if #prefixes == 0 then return end
  vim.api.nvim_buf_set_lines(buf, start_lnum - 1, end_lnum, false, prefixes)
  enter_insert_after_prefix(m, start_lnum, prefixes[1])
end

local function visual_rows()
  local s = vim.fn.getpos("v")
  local e = vim.fn.getpos(".")
  local first, last = s[2], e[2]
  if first > last then first, last = last, first end
  return first, last
end

local function leave_visual()
  if vim.fn.mode():match("[vV\22]") then
    vim.cmd("normal! " .. string.char(27)) -- synchronous: keeps pending typeahead
  end
end

-- insert a new heading at the end of the selected heading's section: right
-- above the next heading, or at the end of the file for the last heading
local function insert_heading_below_toc(toc)
  local m = meta[toc]
  local win = window_showing(toc)
  if not m or not win then return end
  local row = vim.api.nvim_win_get_cursor(win)[1]
  local lnum = m.lnums[row]
  if not lnum or not vim.api.nvim_buf_is_valid(m.source) then return end
  local next_lnum = m.lnums[row + 1]
  local total = vim.api.nvim_buf_line_count(m.source)
  local target = next_lnum and (next_lnum - 1) or total
  if target < lnum then target = lnum end
  if not focus_source_heading(m, target) then return end
  require("markdown").insert_heading_below()
end

local function set_toc_maps(toc)
  vim.api.nvim_buf_set_keymap(toc, "n", "<CR>", "", {
    callback = function() jump(toc) end, desc = "go to heading in the markdown buffer", silent = true })
  vim.api.nvim_buf_set_keymap(toc, "n", "q", "<Cmd>close<CR>",
    { desc = "close the TOC sidebar", silent = true })
  local shifts = {
    { "n", "<S-Left>", -1, "promote heading (fewer #)" },
    { "n", "<S-Right>", 1, "demote heading (more #)" },
    { "x", "<S-Left>", -1, "promote headings in selection (fewer #)" },
    { "x", "<S-Right>", 1, "demote headings in selection (more #)" },
  }
  for _, spec in ipairs(shifts) do
    local mode, lhs, delta, desc = spec[1], spec[2], spec[3], spec[4]
    vim.api.nvim_buf_set_keymap(toc, mode, lhs, "", {
      callback = function()
        if mode == "x" then shift_toc_visual(toc, delta) else shift_toc_current(toc, delta) end
      end,
      desc = desc, silent = true })
  end
  local function map(mode, lhs, callback, desc)
    vim.api.nvim_buf_set_keymap(toc, mode, lhs, "", {
      callback = callback, desc = desc, silent = true })
  end
  map("n", "<S-Down>", function() insert_heading_below_toc(toc) end,
    "insert heading of same level as above in markdown buffer")
  map("n", "dd", function()
    local win = window_showing(toc)
    if not win then return end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    delete_toc_rows(toc, row, row, vim.v.register)
  end, "delete heading and its section")
  map("n", "cc", function() change_toc_current(toc) end,
    "change heading text (keep #)")
  local function yank_current()
    local win = window_showing(toc)
    if not win then return end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    yank_toc_rows(toc, row, row, vim.v.register)
  end
  map("n", "Y", yank_current, "yank heading and its section")
  map("n", "yy", yank_current, "yank heading and its section")
  map("x", "d", function()
    local first, last = visual_rows()
    leave_visual()
    delete_toc_rows(toc, first, last, vim.v.register)
  end, "delete selected heading sections")
  map("x", "Y", function()
    local first, last = visual_rows()
    leave_visual()
    yank_toc_rows(toc, first, last, vim.v.register)
  end, "yank selected heading sections")
  map("x", "y", function()
    local first, last = visual_rows()
    leave_visual()
    yank_toc_rows(toc, first, last, vim.v.register)
  end, "yank selected heading sections")
  map("x", "c", function()
    local first, last = visual_rows()
    leave_visual()
    change_toc_rows(toc, first, last)
  end, "change selected heading sections")
end

function M.open(focus_source)
  local source = vim.api.nvim_get_current_buf()
  if vim.bo[source].filetype ~= "markdown" then
    notify("not a markdown buffer")
    return
  end

  -- reuse an existing TOC for this source, else create one
  local toc
  for buf, m in pairs(meta) do
    if m.source == source and vim.api.nvim_buf_is_valid(buf) then toc = buf end
  end
  if not toc then
    toc = vim.api.nvim_create_buf(true, true) -- listed scratch buffer
    vim.bo[toc].bufhidden = "wipe"
    local ok, name = pcall(vim.api.nvim_buf_set_name, toc, toc_name(source))
    if not ok then name = "toc:buffer" vim.api.nvim_buf_set_name(toc, name) end
    meta[toc] = { source = source, lnums = {} }
    vim.b[toc].markdown_toc = true -- statusline.lua renders TOC info for this buffer
    vim.bo[toc].filetype = "markdowntoc"
    set_toc_maps(toc)
  end
  watch_source(toc)

  -- open (or focus) the window: LEFT-hand vsplit (like <leader>nn's netrw
  -- sidebar), autofit width (capped at a third of the terminal), no numbers
  local win = window_showing(toc)
  if not win then
    vim.cmd("topleft vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, toc)
  end
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.api.nvim_set_current_win(win)
  refresh(toc, true)

  if focus_source then
    local swin = source_window(source)
    if swin then vim.api.nvim_set_current_win(swin) end
  end
end

-- startup variant: opens even for files without headings (hint line), but
-- skips when the markdown window would get < KEEP_TEXT text columns
function M.open_auto()
  local source = vim.api.nvim_get_current_buf()
  local need = MIN_WIDTH + KEEP_TEXT + source_gutter(source) + 1
  if vim.o.columns < need then return end -- too small even for the minimum TOC
  M.open(true) -- focus_source: cursor ends in the markdown buffer
end

-- <C-w>= replacement: equalize normal windows while keeping TOC windows at
-- their current size
function M.equalize_windows()
  local saved = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local buf = vim.api.nvim_win_get_buf(win)
      if meta[buf] then
        saved[win] = { width = vim.wo[win].winfixwidth, height = vim.wo[win].winfixheight }
        vim.wo[win].winfixwidth = true
        vim.wo[win].winfixheight = true
      end
    end
  end
  vim.cmd("wincmd =")
  for win, opts in pairs(saved) do
    if vim.api.nvim_win_is_valid(win) then
      vim.wo[win].winfixwidth = opts.width
      vim.wo[win].winfixheight = opts.height
    end
  end
end

return M
