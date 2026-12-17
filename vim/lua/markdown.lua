-- markdown.lua – Obsidian-parity helpers for markdown buffers.
--
-- Ports of the vault's templater-js templates plus heading level shifting:
--
--   M.paste_path(as_link)     "paste path from clipboard.md" (as_link=false)
--                             "paste path from clipboard as link.md" (as_link=true)
--   M.insert_heading_below()  "templater_insert_heading_of_same_level_as_above.md"
--                             (on an empty line that follows an empty line the
--                             heading replaces that line; after a text line one
--                             blank line separates paragraph and heading; a
--                             closed fold inserts below its whole section)
--   M.shift_heading(delta)    promote (delta=-1) / demote (delta=+1) the
--                             nearest heading at or above the cursor; on a
--                             closed fold every heading inside the fold shifts
--   M.shift_visual(delta)     promote/demote every heading in the selection
--
-- Heading syntax: ATX only (including bare hash runs), levels clamped to 1..6.
local M = {}

local MAX_LEVEL = 6

local function notify(msg)
  vim.notify("Markdown: " .. msg, vim.log.levels.WARN)
end

-- level of an ATX heading line ("## " -> 2), nil if the line is no heading.
-- A bare hash run with no space/text ("###", e.g. while typing a new title)
-- also counts as a heading so that shifting works immediately.
local function heading_level(text)
  local hashes = text:match("^(#+)%s") or text:match("^(#+)$")
  return hashes and #hashes or nil
end

-- nearest heading line number at or above `lnum` (inclusive), nil if none
local function heading_above(lnum)
  for i = lnum, 1, -1 do
    if heading_level(vim.fn.getline(i)) then
      return i
    end
  end
end

-- 0-based byte column of the first text byte after the hashes/separator
local function heading_text_col(text)
  local col = text:match("^#+()") -- 1-based, first byte after the hashes
  while text:sub(col, col):match("%s") do
    col = col + 1
  end
  return col - 1
end

-- ---------------------------------------------------------------------------
-- clipboard path templates
-- ---------------------------------------------------------------------------
local function clipboard_text()
  local text = vim.fn.getreg("+") -- nvim keeps this synced with the clipboard
  if text == nil or text == "" then
    text = vim.fn.system("xclip -o -sel clip 2>/dev/null") or ""
  end
  return (text:gsub("[\r\n]+$", "")) -- xclip appends a newline; clipboards do not
end

local function has_scheme(p)
  return p:match("^%a[%w%.%+%-]*://") ~= nil or p:match("^mailto:") ~= nil
    or p:match("^obsidian:") ~= nil
end

-- strip surrounding quotes, normalize backslashes, wrap in <...> with a
-- file:// scheme unless the path already carries one
local function clean_path(path)
  path = path:gsub('^"', ""):gsub('"$', ""):gsub("\\", "/")
  return "<" .. (has_scheme(path) and path or ("file://" .. path)) .. ">"
end

local function basename(path)
  path = path:gsub('^"', ""):gsub('"$', ""):gsub("\\", "/")
  return path:match("[^/]+$") or ""
end

local function is_multiline(s)
  return s ~= nil and s:find("\n", 1, true) ~= nil
end

-- core of the two paste-path templates (explicit path = testability)
function M.paste_path_from(path, as_link, selection)
  if is_multiline(path) or is_multiline(selection) then
    return path -- template behaviour: raw paste, no transformation
  end
  local clean = clean_path(path)
  if selection ~= nil and selection ~= "" then
    return "[" .. selection .. "](" .. clean .. ")"
  end
  if as_link then
    return "[" .. basename(path) .. "](" .. clean .. ")"
  end
  return clean
end

-- range of the ACTIVE visual selection: mark 'v is its start, the cursor
-- its end; returns (srow, scol0, erow, ecol1) with scol0 <= ecol1 semantics:
-- scol0 is the 0-based first selected byte, ecol1 the 1-based last byte
local function selection_range()
  local s = vim.fn.getpos("v")
  local e = vim.fn.getpos(".")
  local srow, scol = s[2], s[3] - 1
  local erow, ecol = e[2], e[3]
  if vim.fn.mode() == "V" then -- linewise: whole lines
    scol = 0
    ecol = #(vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or "")
  end
  if srow > erow or (srow == erow and scol > ecol) then -- selection drawn backwards
    srow, erow = erow, srow
    scol, ecol = ecol, scol
  end
  return srow, scol, erow, ecol
end

-- insert `text` at (1-based row, 0-based col); text may contain \n
local function insert_at(row, col, text)
  local line = vim.api.nvim_buf_get_lines(0, row - 1, row, true)[1] or ""
  local tail = line:sub(col + 1)
  local parts = vim.split(text, "\n", { plain = true })
  parts[1] = line:sub(1, col) .. parts[1]
  parts[#parts] = parts[#parts] .. tail
  vim.api.nvim_buf_set_lines(0, row - 1, row, true, parts)
  -- cursor right after the inserted text
  vim.api.nvim_win_set_cursor(0, { row + #parts - 1, #parts[#parts] - #tail })
end

-- replace the selection (from selection_range) with `text`; text may contain \n
local function replace_selection(srow, scol, erow, ecol, text)
  local first = vim.api.nvim_buf_get_lines(0, srow - 1, srow, true)[1] or ""
  local last = vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or ""
  local tail = last:sub(ecol + 1)
  local parts = vim.split(text, "\n", { plain = true })
  parts[1] = first:sub(1, scol) .. parts[1]
  parts[#parts] = parts[#parts] .. tail
  vim.api.nvim_buf_set_lines(0, srow - 1, erow, true, parts)
  -- cursor right after the inserted text
  vim.api.nvim_win_set_cursor(0, { srow + #parts - 1, #parts[#parts] - #tail })
end

-- paste the clipboard path at the cursor (normal) or as/around the
-- selection (visual); as_link always produces a markdown link
function M.paste_path(as_link)
  local path = clipboard_text()
  if path == "" then
    notify("the clipboard is empty")
    return
  end
  local mode = vim.fn.mode():sub(1, 1)
  if mode == "v" or mode == "V" or mode == "\22" then
    local srow, scol, erow, ecol = selection_range()
    local sel
    if srow == erow then
      sel = (vim.api.nvim_buf_get_lines(0, srow - 1, srow, true)[1] or "")
        :sub(scol + 1, ecol)
    else
      sel = table.concat(vim.api.nvim_buf_get_lines(0, srow - 1, erow, true), "\n")
    end
    replace_selection(srow, scol, erow, ecol, M.paste_path_from(path, as_link, sel))
    -- leave visual mode right away ("x" = execute the fed keys immediately)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    return
  end
  insert_at(vim.fn.line("."), vim.fn.col(".") - 1, M.paste_path_from(path, as_link, nil))
end

-- ---------------------------------------------------------------------------
-- headings
-- ---------------------------------------------------------------------------
-- cursor onto the first free text byte of the new heading and keep typing
local function place_cursor_for_typing(row, prefix)
  if vim.fn.mode():sub(1, 1) == "i" then
    vim.api.nvim_win_set_cursor(0, { row, #prefix }) -- valid EOL insert position
    return
  end
  -- normal mode: cursor onto the last real byte, then "insert after" it.
  -- Without 'virtualedit' win_set_cursor would clamp there anyway; with it
  -- (this config sets all) an unclamped column past EOL lingers as virtual
  -- space and the following "a" pads the heading with an extra blank.
  vim.api.nvim_win_set_cursor(0, { row, math.max(0, #prefix - 1) })
  -- queued with the "i" flag (front of typeahead, no execution) so it runs
  -- before anything else pending, in every context (maps, tests, scripts)
  vim.api.nvim_feedkeys("a", "in", false)
end

-- template: insert a heading of the same level as the one at/above the
-- cursor line, below the cursor line, cursor on the new heading text
function M.insert_heading_below()
  local lnum = vim.fn.line(".")
  local above = heading_above(lnum)
  local level = above and heading_level(vim.fn.getline(above)) or 1
  local prefix = ("#"):rep(level) .. " "
  -- a closed fold swallows the heading's whole section: insert after the
  -- fold (an open fold behaves like plain text)
  local fold_end = vim.fn.foldclosedend(lnum)
  local target = fold_end > 0 and fold_end or lnum
  local cur = vim.fn.getline(target)
  if fold_end < 0 and cur == "" and target > 1 and vim.fn.getline(target - 1) == "" then
    -- Only replace the cursor line, never a blank line hidden inside a fold.
    vim.api.nvim_buf_set_lines(0, target - 1, target, true, { prefix })
    place_cursor_for_typing(target, prefix)
  elseif cur == "" or heading_level(cur) then
    -- Empty lines and open headings keep their original insertion behaviour.
    vim.api.nvim_buf_set_lines(0, target, target, true, { prefix })
    place_cursor_for_typing(target + 1, prefix)
  elseif target < vim.api.nvim_buf_line_count(0) and vim.fn.getline(target + 1) == "" then
    -- Reuse an existing paragraph separator.
    vim.api.nvim_buf_set_lines(0, target + 1, target + 1, true, { prefix })
    place_cursor_for_typing(target + 2, prefix)
  else
    vim.api.nvim_buf_set_lines(0, target, target, true, { "", prefix })
    place_cursor_for_typing(target + 2, prefix)
  end
end

-- keep the cursor on the same text byte; cursors inside the hash run or
-- separator stay in their column (clamped to the shortened/lengthened line)
local function keep_cursor(cursor, lnum, text, new_text, delta)
  local col
  if vim.fn.mode():sub(1, 1) == "i" then
    -- insert mode: an end-of-line cursor (col == #text) moves with the line
    col = cursor[2] >= heading_text_col(text) and cursor[2] + delta or cursor[2]
  elseif cursor[2] >= #text - 1 then
    -- normal mode: a cursor at end of line stays at end of line
    col = math.max(0, #new_text - 1)
  else
    col = cursor[2] >= heading_text_col(text) and cursor[2] + delta or cursor[2]
  end
  vim.api.nvim_win_set_cursor(0, { lnum, math.max(0, math.min(col, #new_text)) })
end

-- promote/demote the ATX heading on line `lnum` of `buf`; returns true when
-- the line changed. Used by the markdown buffer and the TOC sidebar.
local function shift_line(buf, lnum, delta)
  local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, true)[1]
  local level = line and heading_level(line)
  if not level or level + delta < 1 or level + delta > MAX_LEVEL then return false end
  vim.api.nvim_buf_set_lines(buf, lnum - 1, lnum, true,
    { ("#"):rep(level + delta) .. line:sub(level + 1) })
  return true
end

-- public buffer/line form for callers outside the markdown buffer (TOC sidebar)
function M.shift_heading_at(buf, lnum, delta)
  return shift_line(buf, lnum, delta)
end

-- promote (delta=-1) or demote (delta=+1) the nearest heading at or above the
-- cursor line; clamped at levels 1..6; silent no-op outside any heading.
-- On a closed fold the whole folded section shifts, like selecting it in
-- visual mode and using the same key.
function M.shift_heading(delta)
  local cursor = vim.api.nvim_win_get_cursor(0)
  local lnum = heading_above(vim.fn.line("."))
  if not lnum then
    return
  end
  local text = vim.fn.getline(lnum)
  local fold_start = vim.fn.foldclosed(cursor[1])
  if fold_start > 0 then
    for i = fold_start, vim.fn.foldclosedend(fold_start) do
      shift_line(0, i, delta)
    end
  else
    shift_line(0, lnum, delta)
  end
  local new_text = vim.fn.getline(lnum)
  if lnum == cursor[1] and new_text ~= text then
    keep_cursor(cursor, lnum, text, new_text, #new_text - #text)
  end
end

-- promote/demote every ATX heading inside the current visual selection
function M.shift_visual(delta)
  local srow, _, erow, _ = selection_range()
  for lnum = srow, erow do
    shift_line(0, lnum, delta)
  end
end

return M
