-- markdown_toc.lua – buffer-based markdown TOC sidebar.
--
-- Replaces vim-markdown's location-list TOC for <leader>nt: the TOC is a real
-- (scratch, listed) buffer named "toc:<file>.md" in a right-hand vsplit, so it
-- shows up properly in the tabline and buffer pickers, has its own statusline
-- ("TOC: <file>"), and can be told to quit vim when it is the last window left.
--
--   M.open()              open/focus the TOC for the current markdown buffer
--                         (focus stays in the TOC, cursor on the current entry)
--   M.open_auto()         startup variant: refuses when the terminal is too
--                         small for an 80-column markdown window, and returns
--                         the cursor to the markdown buffer
--
-- TOC content is a snapshot rebuilt on open, on <leader>nt again, and on
-- BufWritePost of the source buffer.
local M = {}

local MIN_WIDTH = 20   -- never narrower than this
local KEEP_TEXT = 80   -- text columns, excluding the number/sign/fold gutters

-- TOC buffer -> { source = bufnr, lnums = { ... }, title = "..." }
local meta = {}

local function notify(msg)
  vim.notify("MarkdownToc: " .. msg, vim.log.levels.WARN)
end

-- ---------------------------------------------------------------------------
-- heading extraction (ATX only, like lua/markdown.lua; skips fenced blocks)
-- ---------------------------------------------------------------------------
-- list of { lnum = 1-based line, level = 1..6, text = "title" }
local function extract_headings(lines)
  local entries = {}
  local fence = nil -- first char of the currently open ``` / ~~~ fence, if any
  for i, line in ipairs(lines) do
    local opener = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if opener then
      local char = opener:sub(1, 1)
      if fence == nil then
        fence = char
      elseif fence == char and line:match("^%s*" .. char .. "+%s*$") then
        fence = nil
      end
    elseif fence == nil then
      local hashes, text = line:match("^(#+)%s+(%S.-)%s*$")
      local level = hashes and #hashes or nil
      if level and level <= 6 then
        entries[#entries + 1] = { lnum = i, level = level, text = text }
      end
    end
  end
  return entries
end

-- TOC display lines + the source line each one points to
local function render(entries)
  local lines, lnums = {}, {}
  for _, e in ipairs(entries) do
    lines[#lines + 1] = string.rep("  ", e.level - 1) .. e.text
    lnums[#lnums + 1] = e.lnum
  end
  return lines, lnums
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

local function fit_width(lines, source, win)
  local max = 0
  for _, l in ipairs(lines) do
    local w = vim.fn.strdisplaywidth(l)
    if w > max then max = w end
  end
  local want = max + vim.fn.getwininfo(win)[1].textoff + 1
  local cap = math.max(0, vim.o.columns - KEEP_TEXT - source_gutter(source) - 1)
  return math.max(MIN_WIDTH, math.min(want, cap))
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

-- (re)fill the TOC buffer from its source
local function refresh(toc)
  local m = meta[toc]
  if not m or not vim.api.nvim_buf_is_valid(m.source) then return end
  local lines, lnums = render(extract_headings(vim.api.nvim_buf_get_lines(m.source, 0, -1, false)))
  vim.bo[toc].modifiable = true
  vim.api.nvim_buf_set_lines(toc, 0, -1, false, #lines > 0 and lines
    or { "(no headings yet — save after adding some)" })
  vim.bo[toc].modifiable = false
  m.lnums = lnums
  local win = window_showing(toc)
  if win then
    vim.api.nvim_win_set_width(win, fit_width(lines, m.source, win))
    sync_cursor(toc)
  end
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
        refresh(toc)
      end
    end
  end,
})

-- when the TOC buffer dies, forget it
vim.api.nvim_create_autocmd("BufWipeout", {
  group = augroup,
  callback = function(args) meta[args.buf] = nil end,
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
-- jump to the heading under the TOC cursor (mapped to <CR> inside the TOC)
local function jump(toc)
  local m = meta[toc]
  local win = window_showing(toc)
  if not m or not win then return end
  local lnum = m.lnums[vim.api.nvim_win_get_cursor(win)[1]]
  if not lnum then return end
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
end

function M.open(focus_source)
  local source = vim.api.nvim_get_current_buf()
  if vim.bo[source].filetype ~= "markdown" then
    notify("not a markdown buffer")
    return
  end
  local entries = extract_headings(vim.api.nvim_buf_get_lines(source, 0, -1, false))
  if #entries == 0 then
    notify("no headings in " .. (vim.api.nvim_buf_get_name(source):match("[^/]+$") or "buffer"))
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
    meta[toc] = { source = source }
    vim.b[toc].markdown_toc = true -- statusline.lua renders TOC info for this buffer
    vim.bo[toc].filetype = "markdowntoc"
    vim.api.nvim_buf_set_keymap(toc, "n", "<CR>", "", {
      callback = function() jump(toc) end, desc = "go to heading in the markdown buffer", silent = true })
    vim.api.nvim_buf_set_keymap(toc, "n", "q", "<Cmd>close<CR>",
      { desc = "close the TOC sidebar", silent = true })
    refresh(toc)
  else
    refresh(toc)
  end

  -- open (or focus) the window: right-hand vsplit, autofit width
  local win = window_showing(toc)
  if not win then
    vim.cmd("rightbelow vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, toc)
  end
  vim.api.nvim_set_current_win(win)
  refresh(toc)

  if focus_source then
    local swin = source_window(source)
    if swin then vim.api.nvim_set_current_win(swin) end
  end
end

-- startup variant: skip when the markdown window would get < KEEP_TEXT columns
function M.open_auto()
  local source = vim.api.nvim_get_current_buf()
  local entries = extract_headings(vim.api.nvim_buf_get_lines(source, 0, -1, false))
  if #entries == 0 then return end
  local need = MIN_WIDTH + KEEP_TEXT + source_gutter(source) + 1
  if vim.o.columns < need then return end -- too small even for the minimum TOC
  M.open(true) -- focus_source: cursor ends in the markdown buffer
end

return M
