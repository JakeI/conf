-- tableview.lua – open the table-like structure under the cursor in an
-- external viewer (sc-im / VisiData), edit it there, and read the result back.
--
-- Supported structures (detected around the cursor, first match wins):
--   * LaTeX   tabular / tabularx / longtable environments
--   * Typst   #table(...) / #grid(...) calls with [cells]
--   * Markdown pipe tables (| a | b | with a --- separator row)
--   * Wide-space separated columns (two or more spaces between columns)
--
-- :TableView [viewer]      open with the default (or given) viewer
-- :TableViewer             telescope-select the viewer and remember it
--                          for this Neovim session
local M = {}

local function notify(msg, level)
  vim.notify("TableView: " .. msg, level or vim.log.levels.WARN)
end

-- TSV round trip helpers ------------------------------------------------------
local function to_tsv(rows)
  local out = {}
  for _, row in ipairs(rows) do
    local cells = vim.tbl_map(function(c) return (c:gsub("\t", "    ")) end, row)
    out[#out + 1] = table.concat(cells, "\t")
  end
  return table.concat(out, "\n") .. "\n"
end

local function from_tsv(text)
  local rows = {}
  for line in vim.gsplit(text, "\n", { plain = true }) do
    if line ~= "" then rows[#rows + 1] = vim.split(line, "\t", { plain = true }) end
  end
  return rows
end

-- =============================================================================
--  Markdown pipe tables
-- =============================================================================
local function is_md_line(line)
  return line:match("^%s*|.*|%s*$") ~= nil
end

-- split "| a | b |" into {"a", "b"}; respects escaped pipes (\|)
local function md_cells(line)
  local s = line:match("^%s*|(.*)|%s*$")
  s = s:gsub("\\|", "\1")
  local cells = {}
  for c in vim.gsplit(s, "|", { plain = true }) do
    cells[#cells + 1] = c:gsub("\1", "\\|"):gsub("^%s+", ""):gsub("%s+$", "")
  end
  return cells
end

local function is_md_sep(cells)
  if #cells == 0 then return false end
  for _, c in ipairs(cells) do
    if c:match("^:?-+:?$") == nil then return false end
  end
  return true
end

local function parse_md(lines)
  local rows, sep = {}, nil
  for _, line in ipairs(lines) do
    local cells = md_cells(line)
    if is_md_sep(cells) and #rows > 0 then
      sep = cells
    else
      rows[#rows + 1] = cells
    end
  end
  if sep == nil then return nil end -- not a real table (no --- row)
  return { rows = rows, sep = sep }
end

local function render_md(rows, sep)
  -- Match what table-mode realign produces (the plugin realigns markdown
  -- tables on its own, so anything else gets rewritten anyway): cells padded
  -- per column alignment, separator dashes filling the whole cell width,
  -- alignment colons kept at the cell edges. Columns added in the viewer get
  -- a plain left-aligned --- column.
  local n = #sep
  for _, r in ipairs(rows) do n = math.max(n, #r) end
  local widths, aligns = {}, {}
  for i = 1, n do
    widths[i] = 0
    for _, r in ipairs(rows) do
      if r[i] then widths[i] = math.max(widths[i], vim.fn.strdisplaywidth(r[i])) end
    end
    if widths[i] < 1 then widths[i] = 1 end
    local s = sep[i] or ""
    local left = s:sub(1, 1) == ":"
    local right = s:sub(-1) == ":"
    aligns[i] = left and right and "center" or (right and "right" or "left")
  end
  local function pad(s, i)
    local filler = widths[i] - vim.fn.strdisplaywidth(s)
    if filler <= 0 then return s end
    if aligns[i] == "right" then return string.rep(" ", filler) .. s end
    if aligns[i] == "center" then
      local l = math.floor(filler / 2)
      return string.rep(" ", l) .. s .. string.rep(" ", filler - l)
    end
    return s .. string.rep(" ", filler)
  end
  local out = {}
  for _, r in ipairs(rows) do
    local cells = {}
    for i = 1, n do cells[i] = pad(r[i] or "", i) end
    out[#out + 1] = "| " .. table.concat(cells, " | ") .. " |"
  end
  local sepcells = {}
  for i = 1, n do
    local s = sep[i] or "---"
    local left = s:sub(1, 1) == ":"
    local right = s:sub(-1) == ":"
    local dashes = math.max(widths[i] + 2 - (left and 1 or 0) - (right and 1 or 0), 1)
    sepcells[i] = (left and ":" or "") .. string.rep("-", dashes) .. (right and ":" or "")
  end
  table.insert(out, 2, "|" .. table.concat(sepcells, "|") .. "|")
  return out
end

-- =============================================================================
--  Wide-space separated columns
-- =============================================================================
local WS = "%s%s+" -- column separator: two or more spaces

local function is_ws_line(line)
  return line:match("%S" .. WS .. "%S") ~= nil
end

local function parse_ws(lines)
  local rows = {}
  for _, line in ipairs(lines) do
    local cells = {}
    for c in vim.gsplit(line, WS) do
      cells[#cells + 1] = c
    end
    rows[#rows + 1] = cells
  end
  return { rows = rows }
end

local function render_ws(rows)
  local n, widths = 0, {}
  for _, r in ipairs(rows) do n = math.max(n, #r) end
  for i = 1, n do
    widths[i] = 0
    for _, r in ipairs(rows) do
      if r[i] then widths[i] = math.max(widths[i], vim.fn.strdisplaywidth(r[i])) end
    end
  end
  local out = {}
  for _, r in ipairs(rows) do
    local cells = {}
    for i = 1, n do
      local c = r[i] or ""
      cells[i] = c .. string.rep(" ", widths[i] - vim.fn.strdisplaywidth(c))
    end
    out[#out + 1] = vim.trim(table.concat(cells, "  "))
  end
  return out
end

-- =============================================================================
--  LaTeX tabular family
-- =============================================================================
local function is_rule(line)
  return (line:match("^%s*\\hline") or line:match("^%s*\\midrule")
    or line:match("^%s*\\toprule") or line:match("^%s*\\bottomrule")
    or line:match("^%s*\\cmidrule") or line:match("^%s*\\cline")
    or line:match("^%s*\\hdashline")) ~= nil
end

-- trailing rules glued to a row:  "a & b \\ \hline"
local function strip_trailing_rules(chunk)
  local rules = {}
  while true do
    local r = chunk:match("(\\hline)%s*$") or chunk:match("(\\midrule)%s*$")
      or chunk:match("(\\toprule)%s*$") or chunk:match("(\\bottomrule)%s*$")
      or chunk:match("(\\cmidrule%b())%s*$") or chunk:match("(\\cline%b{})%s*$")
      or chunk:match("(\\hdashline)%s*$")
    if not r then break end
    table.insert(rules, 1, r)
    chunk = vim.trim(chunk:sub(1, #chunk - #r))
  end
  return chunk, rules
end

-- split the tabular body into segments at row separators (\\, \\*, \\[len]);
-- returns segments, and for each segment the separator argument that follows it
local function latex_segments(text)
  local segs, separgs = {}, {}
  local cur, i, n = {}, 1, #text
  local function push()
    segs[#segs + 1] = table.concat(cur)
    cur = {}
  end
  while i <= n do
    local c = text:sub(i, i)
    if c == "\\" and text:sub(i + 1, i + 1) == "\\" then
      push()
      local arg = ""
      local j = i + 2
      if text:sub(j, j) == "*" then arg = "*"; j = j + 1 end
      if text:sub(j, j) == "[" then
        local close = text:find("]", j + 1, true)
        if close then arg = arg .. text:sub(j, close); j = close end
      end
      separgs[#segs] = arg
      i = j
    else
      cur[#cur + 1] = c
      i = i + 1
    end
  end
  push()
  return segs, separgs
end

local function latex_items(text)
  local items = {} -- {t="rule",text} | {t="row",cells,separg}
  local segs, separgs = latex_segments(text)
  for si, seg in ipairs(segs) do
    local last_row_item
    for _, line in ipairs(vim.split(seg, "\n")) do
      line = vim.trim(line)
      if line ~= "" then
        if is_rule(line) then
          last_row_item = nil
          items[#items + 1] = { t = "rule", text = line }
        else
          local chunk, rules = strip_trailing_rules(line)
          if chunk ~= "" then
            local cells = {}
            local protected = chunk:gsub("\\&", "\2")
            for c in vim.gsplit(protected, "&", { plain = true }) do
              cells[#cells + 1] = vim.trim(c:gsub("\2", "\\&"))
            end
            if #cells > 0 then
              last_row_item = { t = "row", cells = cells }
              items[#items + 1] = last_row_item
            end
          end
          for _, r in ipairs(rules) do
            last_row_item = nil
            items[#items + 1] = { t = "rule", text = r }
          end
        end
      end
    end
    -- a separator like \\[5pt] belongs to the last row of its segment
    if separgs[si] and last_row_item then
      last_row_item.separg = separgs[si]
    end
  end
  return items
end

local function parse_latex(lines)
  local items = latex_items(table.concat(lines, "\n"))
  local nrows = 0
  for _, it in ipairs(items) do
    if it.t == "row" then nrows = nrows + 1 end
  end
  if nrows == 0 then return nil end
  return { items = items, nrows = nrows }
end

-- rebuild the tabular body: rows keep their positions when the row count is
-- unchanged; added rows are appended, removed rows drop out (rules too)
local function render_latex(meta, rows)
  local function row_line(row, separg)
    return table.concat(row, " & ") .. " \\\\" .. (separg or "")
  end
  local out, i = {}, 1
  if #rows == meta.nrows then
    for _, it in ipairs(meta.items) do
      if it.t == "rule" then
        out[#out + 1] = it.text
      else
        out[#out + 1] = row_line(rows[i], it.separg)
        i = i + 1
      end
    end
  else
    for _, row in ipairs(rows) do out[#out + 1] = row_line(row) end
  end
  return out
end

-- =============================================================================
--  Typst #table() / #grid()
-- =============================================================================
local function typst_items(text)
  local items = {}
  local depth, cur = 0, {}
  local function flush()
    local s = vim.trim(table.concat(cur))
    cur = {}
    if s == "" then return end
    local inner = s:match("^%b[]$")
    if inner then
      items[#items + 1] = { t = "cell", value = vim.trim(inner:sub(2, -2)) }
    else
      items[#items + 1] = { t = "arg", text = s }
    end
  end
  local i, n = 1, #text
  while i <= n do
    local c = text:sub(i, i)
    if c == "[" or c == "(" then depth = depth + 1
    elseif c == "]" or c == ")" then depth = depth - 1
    elseif c == '"' then -- skip string literals verbatim
      table.insert(cur, c)
      i = i + 1
      while i <= n do
        local d = text:sub(i, i)
        table.insert(cur, d)
        if d == "\\" then table.insert(cur, text:sub(i + 1, i + 1)); i = i + 1
        elseif d == '"' then break end
        i = i + 1
      end
    elseif c == "," and depth == 0 then
      flush()
      i = i + 1
      goto continue
    end
    table.insert(cur, c)
    ::continue::
    i = i + 1
  end
  flush()
  return items
end

local function parse_typst(lines)
  local text = table.concat(lines, "\n")
  -- strip the call head "#table(" (kept by the renderer) and the trailing ")"
  text = text:gsub("^%s*#[^\n]*%(", "", 1)
  text = text:match("^(.*)%)%s*$") or text
  local items = typst_items(text)
  local ncols, cells = nil, {}
  for _, it in ipairs(items) do
    if it.t == "cell" then cells[#cells + 1] = it.value end
    if it.t == "arg" then
      local c = it.text:match("^columns%s*:%s*(.+)$")
      if c then
        local arr = c:match("^%b()$")
        if arr then
          local inner = arr:sub(2, -2)
          ncols = inner:match("^%s*$") and 0 or #vim.split(inner, ",")
        else
          ncols = tonumber(vim.trim(c)) or 1
        end
      end
    end
  end
  if #cells == 0 then return nil end
  return { items = items, ncols = ncols or 1 }
end

local function render_typst(meta, rows, prefix)
  -- rebuild the call: non-cell arguments keep their text, cells get the new
  -- values, one cell per line; extra cells are appended
  local function cell(row, fallback)
    local v = row and row[1] or fallback
    return "[" .. v .. "]"
  end
  local out = { prefix }
  local i = 1
  for _, it in ipairs(meta.items) do
    if it.t == "cell" then
      out[#out + 1] = cell(rows[i], it.value)
      i = i + 1
    else
      out[#out + 1] = it.text
    end
  end
  while i <= #rows do
    out[#out + 1] = cell(rows[i])
    i = i + 1
  end
  local lines = {}
  for i2, s in ipairs(out) do
    -- every argument gets a comma; the head line and the ")" must not
    if i2 == 1 then
      lines[#lines + 1] = s
    elseif i2 == #out then
      lines[#lines + 1] = "  " .. s
    else
      lines[#lines + 1] = "  " .. s .. ","
    end
  end
  lines[#lines + 1] = ")"
  return lines
end

-- =============================================================================
--  Detection: find the structure containing the cursor
-- =============================================================================
local detectors = {}

function detectors.latex(bufnr, lnum)
  local begin_line
  for l = lnum, 1, -1 do
    local s = vim.api.nvim_buf_get_lines(bufnr, l - 1, l, true)[1]
    if s:find("\\begin%s*{tabular[%*x]?", 1, false)
      or s:find("\\begin%s*{longtable", 1, false) then
      begin_line = l
      break
    end
    -- an \end line above the cursor (but not the cursor's own line) means we
    -- are outside of any tabular
    if l < lnum and (s:find("\\end%s*{tabular", 1, false) or s:find("\\end%s*{longtable", 1, false)) then
      return nil
    end
  end
  if not begin_line then return nil end
  local begin_text = vim.api.nvim_buf_get_lines(bufnr, begin_line - 1, begin_line, true)[1]
  local kind = begin_text:match("\\begin%s*{(tabular[%*x]?)}")
    or begin_text:match("\\begin%s*{(longtable)}")
  local end_line
  for l = begin_line + 1, vim.api.nvim_buf_line_count(bufnr) do
    local s = vim.api.nvim_buf_get_lines(bufnr, l - 1, l, true)[1]
    if s:find("\\end%s*{" .. vim.pesc(kind) .. "}", 1, false) then end_line = l break end
  end
  if not end_line or lnum > end_line then return nil end
  return {
    kind = "latex", start = begin_line, end_ = end_line,
    parse = function(lines) return parse_latex(lines) end,
  }
end

function detectors.typst(bufnr, lnum)
  local begin_line, prefix
  for l = lnum, 1, -1 do
    local s = vim.api.nvim_buf_get_lines(bufnr, l - 1, l, true)[1]
    local p = s:find("#%s*tablex?%s*%(") or s:find("#%s*grid%s*%(")
    if p then
      begin_line = l
      prefix = s:sub(1, s:find("%(", p))
      break
    end
  end
  if not begin_line then return nil end
  -- collect the balanced parens of the call
  local depth, end_line, l = 0, nil, begin_line
  while l <= vim.api.nvim_buf_line_count(bufnr) and not end_line do
    local s = vim.api.nvim_buf_get_lines(bufnr, l - 1, l, true)[1]
    for ch in vim.gsplit(s, "", { plain = true }) do
      if ch == "(" then depth = depth + 1
      elseif ch == ")" then
        depth = depth - 1
        if depth == 0 then end_line = l break end
      end
    end
    l = l + 1
  end
  if not end_line or lnum > end_line then return nil end
  return {
    kind = "typst", start = begin_line, end_ = end_line, prefix = prefix,
    parse = function(lines) return parse_typst(lines) end,
  }
end

local function expand_block(bufnr, lnum, is_line, stop_at_nonempty)
  local first, last = lnum, lnum
  while first > 1 and is_line(vim.api.nvim_buf_get_lines(bufnr, first - 2, first - 1, true)[1]) do
    first = first - 1
  end
  local n = vim.api.nvim_buf_line_count(bufnr)
  while last < n and is_line(vim.api.nvim_buf_get_lines(bufnr, last, last + 1, true)[1]) do
    last = last + 1
  end
  return first, last
end

function detectors.markdown(bufnr, lnum)
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, true)[1]
  if not is_md_line(line) then return nil end
  local first, last = expand_block(bufnr, lnum, is_md_line)
  local meta = parse_md(vim.api.nvim_buf_get_lines(bufnr, first - 1, last, true))
  if not meta then return nil end -- pipe block without a --- separator row
  return {
    kind = "markdown", start = first, end_ = last,
    parse = function(lines) return parse_md(lines) end,
  }
end

function detectors.whitespace(bufnr, lnum)
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, true)[1]
  if not is_ws_line(line) then return nil end
  local first, last = expand_block(bufnr, lnum, is_ws_line)
  if last - first < 1 then return nil end -- need at least 2 lines
  local meta = parse_ws(vim.api.nvim_buf_get_lines(bufnr, first - 1, last, true))
  return {
    kind = "whitespace", start = first, end_ = last,
    parse = function(lines) return parse_ws(lines) end,
  }
end

--- Detect the table structure containing the cursor.
--- Returns nil or {kind, start, end_, rows, render}
function M.detect(bufnr, lnum)
  bufnr = bufnr or 0
  lnum = lnum or vim.api.nvim_win_get_cursor(0)[1]
  for _, name in ipairs({ "latex", "typst", "markdown", "whitespace" }) do
    local ok, t = pcall(detectors[name], bufnr, lnum)
    if ok and t then
      local lines = vim.api.nvim_buf_get_lines(bufnr, t.start - 1, t.end_, true)
      -- for LaTeX only the body between \begin{...} and \end{...} is data
      if t.kind == "latex" then lines = vim.list_slice(lines, 2, #lines - 1) end
      local ok2, meta = pcall(t.parse, lines)
      if ok2 and meta then
        if t.kind == "latex" then
          t.rows = {}
          for _, it in ipairs(meta.items) do
            if it.t == "row" then t.rows[#t.rows + 1] = it.cells end
          end
          t.render = function(rows) return render_latex(meta, rows) end
        elseif t.kind == "typst" then
          t.rows = {}
          for _, it in ipairs(meta.items) do
            if it.t == "cell" then t.rows[#t.rows + 1] = { it.value } end
          end
          t.render = function(rows) return render_typst(meta, rows, t.prefix) end
        elseif t.kind == "markdown" then
          t.rows = meta.rows
          t.render = function(rows) return render_md(rows, meta.sep) end
        else
          t.rows = meta.rows
          t.render = function(rows) return render_ws(rows) end
        end
        return t
      end
    end
  end
  return nil
end

-- =============================================================================
--  Viewers
-- =============================================================================
M.viewers = {
  ["sc-im"] = {
    bin = "sc-im",
    desc = "sc-im spreadsheet (default)",
    argv = function(path) return { "sc-im", path } end,
  },
  ["visidata"] = {
    bin = "vd",
    desc = "VisiData terminal data explorer",
    argv = function(path) return { "vd", path } end,
  },
}

function M.available()
  local out = {}
  for name, v in pairs(M.viewers) do
    out[#out + 1] = { name = name, desc = v.desc, bin = v.bin,
      available = vim.fn.executable(v.bin) == 1 }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- =============================================================================
--  Open / edit loop
-- =============================================================================
local active -- { tsv = path, opener_win = winid, start = lnum }

local function read_back(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

function M.open(name)
  local t = M.detect()
  if not t then
    notify("no table under the cursor (supported: LaTeX tabular, Typst table, "
      .. "Markdown pipe table, wide-space columns)")
    return
  end
  name = name or vim.g.table_viewer or "sc-im"
  local viewer = M.viewers[name]
  if not viewer then
    notify("unknown viewer '" .. name .. "' (available: "
      .. table.concat(vim.tbl_keys(M.viewers), ", ") .. ")")
    return
  end
  if vim.fn.executable(viewer.bin) ~= 1 then
    notify("'" .. viewer.bin .. "' not found in PATH, doing nothing", vim.log.levels.ERROR)
    return
  end

  local tsv_path = vim.fn.tempname() .. ".tab"
  vim.fn.writefile(vim.split(to_tsv(t.rows), "\n", { plain = true }), tsv_path)
  active = { tsv = tsv_path, opener_win = vim.api.nvim_get_current_win(), start = t.start }

  vim.cmd("botright new")
  local term_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_option_value("buflisted", false, { buf = term_buf })
  -- drop straight into Terminal mode so keys reach sc-im without a manual `i`
  vim.defer_fn(function()
    if vim.api.nvim_buf_is_valid(term_buf) and vim.api.nvim_win_get_buf(0) == term_buf then
      vim.cmd("startinsert")
    end
  end, 60)
  vim.fn.jobstart(viewer.argv(tsv_path), {
    term = true,
    on_exit = vim.schedule_wrap(function()
      -- close the terminal window if it is still around
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(w) == term_buf then pcall(vim.cmd, "close") end
      end
      if vim.api.nvim_win_is_valid(active.opener_win) then
        vim.api.nvim_set_current_win(active.opener_win)
      end
      local text = read_back(active.tsv)
      if not text then notify("could not read back " .. active.tsv) return end
      local rows = from_tsv(text)
      if #rows == 0 then return end
      local bufnr = vim.api.nvim_win_is_valid(active.opener_win)
        and vim.api.nvim_win_get_buf(active.opener_win) or 0
      local t2 = M.detect(bufnr, active.start)
      if not t2 or t2.kind ~= t.kind then
        notify("table under the cursor changed while the viewer was open; "
          .. "edited data kept in " .. active.tsv)
        return
      end
      local new_lines = t2.render(rows)
      if t2.kind == "latex" then
        table.insert(new_lines, 1,
          vim.api.nvim_buf_get_lines(bufnr, t2.start - 1, t2.start, true)[1])
        table.insert(new_lines,
          vim.api.nvim_buf_get_lines(bufnr, t2.end_ - 1, t2.end_, true)[1])
      end
      vim.api.nvim_buf_set_lines(bufnr, t2.start - 1, t2.end_, false, new_lines)
      vim.fn.delete(active.tsv)
      notify("table updated from " .. name, vim.log.levels.INFO)
    end),
  })
end

function M.pick()
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  pickers.new({}, {
    prompt_title = "Table viewer",
    finder = finders.new_table({
      results = M.available(),
      entry_maker = function(e)
        return {
          value = e,
          display = e.available and (e.name .. "  (" .. e.desc .. ")")
            or (e.name .. "  [not in PATH]"),
          ordinal = e.name,
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry(prompt_bufnr)
        actions.close(prompt_bufnr)
        if not sel then return end
        vim.g.table_viewer = sel.value.name -- remember for this session
        M.open(sel.value.name)
      end)
      return true
    end,
  }):find()
end

vim.api.nvim_create_user_command("TableView", function(args)
  M.open(args.args ~= "" and args.args or nil)
end, { nargs = "?", desc = "Open the table under the cursor in a viewer" })

vim.api.nvim_create_user_command("TableViewer", function()
  M.pick()
end, { desc = "Pick the table viewer (remembered for this session)" })

return M
