-- aipaste.lua – AI Advanced Paste: run text transformations on a selection
-- through the opencode CLI (PowerToys "Advanced Paste" parity).
--
-- The actions live in aipaste-prompts.yaml (next to init.lua, see the header
-- there for the format and the {text}/{language}/{textwidth} placeholders).
--
-- Usage:
--   :AIPaste [name]        run an action on the selection (visual / operator
--                          range / line range); without a name the Telescope
--                          picker opens (normal mode: the paragraph around
--                          the cursor)
--   :AIPasteCustom {query} send the selection with a free-form query
--   :AIModel [id]          pick/show the model (Telescope picker annotated
--                          with local / KIT / hosted / free)
--   :AIPasteSession [on|off]
--                          use the newest opencode session of this folder/repo
--                          instead of a standalone archived run
--
-- Mappings (see setup()): <leader>z group; the action keys are operators in
-- normal mode (<leader>zfap = professionalize a paragraph) and selection
-- mappings in visual mode.
--
-- Variables:
--   vim.g.aipaste_model         model id (default kit/kit.glm-5.3-flash)
--   vim.g.aipaste_prompts_file  prompts yaml path
--   vim.g.aipaste_use_session   true = continue the newest opencode session
--                               of this project instead of a standalone run
--   vim.g.aipaste_timeout       seconds until the run is killed (default 180)
local M = {}

local DEFAULT_MODEL = "kit/kit.glm-5.3-flash"

local function notify(msg, level)
  vim.notify("AIPaste: " .. msg, level or vim.log.levels.WARN)
end

-- ---------------------------------------------------------------------------
-- prompts yaml (subset: top-level list of maps, one block scalar per item)
-- ---------------------------------------------------------------------------
local function parse_prompts(path)
  local lines = {}
  for line in io.lines(path) do
    lines[#lines + 1] = line
  end
  local items, i = {}, 1
  while i <= #lines do
    local line = lines[i]
    if line:match("^%s*#") or line:match("^%s*$") then
      i = i + 1
    elseif line:match("^%- ") then
      local item = { name = line:match("^%-%s*name:%s*(%S.*%S)"), desc = "", key = "",
        output = "replace", prompt = "" }
      i = i + 1
      local in_block = false
      while i <= #lines do
        local l = lines[i]
        if l:match("^%s*$") then
          if in_block then
            item.prompt = item.prompt .. "\n"
          end
          i = i + 1
        elseif in_block and l:sub(1, 4) == "    " then
          -- block content (may itself contain "- " bullet lines)
          item.prompt = item.prompt .. l:sub(5) .. "\n"
          i = i + 1
        elseif l:sub(1, 2) == "- " then
          break -- next item
        else
          local field, value = l:match("^  (%a+): (.*)$")
          if field == "prompt" then
            in_block = true
            item.prompt = ""
          elseif field then
            item[field] = value
          end
          i = i + 1
        end
      end
      item.prompt = (item.prompt:gsub("\n+$", ""))
      items[#items + 1] = item
    else
      i = i + 1
    end
  end
  return items
end

-- cached parse (re-parsed when the file changes on disk)
local prompts_cache, prompts_cache_mtime
local function prompts_path()
  if vim.g.aipaste_prompts_file then
    return vim.g.aipaste_prompts_file
  end
  -- prompts live next to the module (init.lua prepends ~/conf/vim to rtp,
  -- so stdpath("config") is not necessarily where this file lives)
  local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
  return vim.fs.joinpath(here, "..", "aipaste-prompts.yaml")
end
local function prompts()
  local path = prompts_path()
  local mtime = vim.fn.getftime(path)
  if not prompts_cache or prompts_cache_mtime ~= mtime then
    local ok, items = pcall(parse_prompts, path)
    if not ok or #items == 0 then
      notify(("cannot read actions from %s%s"):format(path,
        type(items) == "string" and (": " .. items) or ""), vim.log.levels.ERROR)
      return nil
    end
    prompts_cache, prompts_cache_mtime = items, mtime
  end
  return prompts_cache
end

local function find_action(name)
  for _, item in ipairs(prompts() or {}) do
    if item.name == name then
      return item
    end
  end
  notify(("no action named %s"):format(name), vim.log.levels.ERROR)
  return nil
end

-- ---------------------------------------------------------------------------
-- selection handling (same rules as markdown.lua: mark 'v + cursor)
-- ---------------------------------------------------------------------------
local function visual_active()
  local m = vim.fn.mode():sub(1, 1)
  return m == "v" or m == "V" or m == "\22"
end

-- (srow, scol0, erow, ecol1): scol0 is the first selected byte (0-based),
-- ecol1 the last selected byte (1-based); linewise selects whole lines
local function selection_range()
  local v = vim.fn.getpos("v")
  local c = vim.fn.getpos(".")
  local srow, scol = v[2], v[3] - 1
  local erow, ecol = c[2], c[3]
  if vim.fn.mode() == "V" then
    scol = 0
    ecol = #(vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or "")
  end
  if srow > erow or (srow == erow and scol > ecol) then
    srow, erow = erow, srow
    scol, ecol = ecol, scol
  end
  return srow, scol, erow, ecol
end

local function lines_between(srow, erow)
  return vim.api.nvim_buf_get_lines(0, srow - 1, erow, true)
end

local function lines_unchanged(srow, erow, snapshot)
  return vim.deep_equal(lines_between(srow, erow), snapshot)
end

-- everything needed to apply a result later, even if the picker/other
-- windows intervene first
local function capture_selection()
  local srow, scol, erow, ecol = selection_range()
  return { buf = vim.api.nvim_get_current_buf(), srow = srow, scol = scol,
    erow = erow, ecol = ecol, snapshot = lines_between(srow, erow) }
end

-- capture a line range (Ex command '<,'>) for later application
local function capture_range(srow, erow)
  local ecol = #(vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or "")
  return { buf = vim.api.nvim_get_current_buf(), srow = srow, scol = 0,
    erow = erow, ecol = ecol, snapshot = lines_between(srow, erow) }
end

local function selection_text(sel)
  local text = table.concat(sel.snapshot, "\n")
  if sel.srow == sel.erow then
    text = text:sub(sel.scol + 1, sel.ecol)
  end
  return text
end

-- replace the byte range with `text` (may contain \n); cursor after the text
local function replace_range(sel, text)
  local srow, scol, erow, ecol = sel.srow, sel.scol, sel.erow, sel.ecol
  local first = vim.api.nvim_buf_get_lines(0, srow - 1, srow, true)[1] or ""
  local last = vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or ""
  local tail = last:sub(ecol + 1)
  local parts = vim.split(text, "\n", { plain = true })
  parts[1] = first:sub(1, scol) .. parts[1]
  parts[#parts] = parts[#parts] .. tail
  vim.api.nvim_buf_set_lines(0, srow - 1, erow, true, parts)
  vim.api.nvim_win_set_cursor(0, { srow + #parts - 1, #parts[#parts] - #tail })
end

-- insert `text` as new lines below the range
local function insert_below(erow, text)
  local parts = vim.split(text, "\n", { plain = true })
  vim.api.nvim_buf_set_lines(0, erow, erow, true, parts)
  vim.api.nvim_win_set_cursor(0, { erow + #parts, 0 })
end

local function float_result(text, title)
  local lines = vim.split(text, "\n", { plain = true })
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  local vimwidth = vim.api.nvim_win_get_width(0)
  local vimheight = vim.api.nvim_win_get_height(0)
  local win_width = math.min(width + 2, math.max(vimwidth - 4, 20))
  local win_height = math.min(#lines, math.max(vimheight - 6, 3))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  vim.bo[buf].filetype = "markdown"
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.floor((vimheight - win_height) / 2),
    col = math.floor((vimwidth - win_width) / 2),
    width = win_width,
    height = win_height,
    border = "rounded",
    style = "minimal",
    title = title,
    title_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, silent = true })
  vim.keymap.set("n", "<Esc>", "<Cmd>close<CR>", { buffer = buf, silent = true })
end

-- ---------------------------------------------------------------------------
-- backend: opencode run
-- ---------------------------------------------------------------------------
local function substitute(template, text, language, textwidth)
  return template
    :gsub("{language}", function() return language end)
    :gsub("{textwidth}", function() return tostring(textwidth) end)
    :gsub("{text}", function() return text end)
end

-- newest opencode session for the current project (the running session);
-- `opencode session list` is already scoped to the project of the cwd
local function current_session()
  local res = vim.fn.system({ "opencode", "session", "list", "--format", "json", "-n", "30" })
  if vim.v.shell_error ~= 0 or res == "" then
    return nil
  end
  local ok, sessions = pcall(vim.json.decode, res)
  if not ok or type(sessions) ~= "table" then
    return nil
  end
  local cwd = vim.fn.getcwd()
  for _, s in ipairs(sessions) do -- newest first
    if s.directory == cwd then
      return s.id
    end
  end
  return sessions[1] and sessions[1].id or nil
end

-- parse `opencode run --format json` (jsonl): concat the text parts
local function parse_run_output(stdout)
  local out = {}
  for line in (stdout .. "\n"):gmatch("([^\n]*)\n") do
    if line:sub(1, 1) == "{" then
      local ok, ev = pcall(vim.json.decode, line)
      if ok and ev.type == "text" and ev.part and ev.part.text then
        out[#out + 1] = ev.part.text
      end
    end
  end
  return (table.concat(out, "\n"):gsub("\n+$", ""))
end

local function finish(result, item, sel)
  if not vim.api.nvim_buf_is_valid(sel.buf) then
    notify("buffer was closed while running; result shown in a popup")
    float_result(result, item.name)
    return
  end
  vim.api.nvim_set_current_buf(sel.buf)
  if not lines_unchanged(sel.srow, sel.erow, sel.snapshot) then
    notify("the selection changed while running; result shown in a popup")
    float_result(result, item.name)
    return
  end
  if item.output == "below" then
    insert_below(sel.erow, result)
  elseif item.output == "float" then
    float_result(result, item.name)
  else
    replace_range(sel, result)
  end
end

-- run `item` on `text`; the result is applied to the recorded selection
function M.run(item, text, sel)
  local language = vim.bo[sel.buf].filetype ~= "" and vim.bo[sel.buf].filetype or "plain text"
  local textwidth = vim.bo[sel.buf].textwidth > 0 and vim.bo[sel.buf].textwidth or 80
  local prompt = substitute(item.prompt, text, language, textwidth)

  local argv = { "opencode", "run", "--format", "json" }
  local model = vim.g.aipaste_model or DEFAULT_MODEL
  if vim.g.aipaste_use_session then
    local session = current_session()
    if session then
      table.insert(argv, "-s")
      table.insert(argv, session)
    else
      notify("no opencode session found; running standalone", vim.log.levels.INFO)
    end
  end
  if not vim.tbl_contains(argv, "-s") then
    argv[#argv + 1] = "--archived" -- scripted one-shots stay out of session lists
  end
  table.insert(argv, "-m")
  table.insert(argv, model)
  table.insert(argv, prompt)

  notify(("running %q with %s…"):format(item.name, model), vim.log.levels.INFO)
  local timeout = vim.g.aipaste_timeout or 180
  vim.system(argv, { text = true, timeout = timeout * 1000 }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local err = (res.stderr or ""):gsub("%s+$", "")
        err = #err > 400 and err:sub(-400) or err
        -- nvim's vim.system reports its own timeout kill as exit 124/SIGTERM
        local why = res.code == 124
          and ("killed after %d s (timeout)"):format(timeout)
          or ("exit code %d"):format(res.code)
        notify(("run failed (%s): %s"):format(why, err), vim.log.levels.ERROR)
        return
      end
      local out = parse_run_output(res.stdout or "")
      if out == "" then
        notify("the model returned no text; nothing was changed", vim.log.levels.ERROR)
        return
      end
      finish(out, item, sel)
    end)
  end)
end

-- ---------------------------------------------------------------------------
-- entry points (before the pickers, which close over these)
-- ---------------------------------------------------------------------------
-- run `item` on the currently captured/active selection
local function run_on_selection(item, sel)
  sel = sel or capture_selection()
  local text = selection_text(sel)
  if text == "" then
    notify("the selection is empty")
    return
  end
  if not sel.snapshot then -- called while visual is active
    sel.snapshot = lines_between(sel.srow, sel.erow)
  end
  if visual_active() then -- leave visual mode before the long-running call
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true),
      "nx", false)
  end
  M.run(item, text, sel)
end

-- run action `name` on the current visual selection
function M.apply(name)
  local item = find_action(name)
  if not item then
    return
  end
  if not visual_active() then
    notify(("no selection; use the operator form (<leader>z%s{motion})"):format(
      item.key ~= "" and item.key or "?"))
    return
  end
  run_on_selection(item)
end

-- run an action on the paragraph (non-blank block) around the cursor; the
-- range is computed directly (vip would leave the mode change deferred inside
-- pickers/command callbacks, so mode() cannot be trusted here)
local function apply_paragraph(item)
  local last = vim.api.nvim_buf_line_count(0)
  local srow = vim.api.nvim_win_get_cursor(0)[1]
  while srow < last and vim.api.nvim_buf_get_lines(0, srow - 1, srow, true)[1] == "" do
    srow = srow + 1 -- like vip: skip blank lines to the next paragraph
  end
  local erow = srow
  while erow < last and vim.api.nvim_buf_get_lines(0, erow, erow + 1, true)[1] ~= "" do
    erow = erow + 1
  end
  while srow > 1 and vim.api.nvim_buf_get_lines(0, srow - 2, srow - 1, true)[1] ~= "" do
    srow = srow - 1
  end
  local ecol = #(vim.api.nvim_buf_get_lines(0, erow - 1, erow, true)[1] or "")
  -- leave visual mode before the (long-running) call
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true),
    "nx", false)
  local sel = { buf = vim.api.nvim_get_current_buf(), srow = srow, scol = 0,
    erow = erow, ecol = ecol, snapshot = lines_between(srow, erow) }
  M.run(item, selection_text(sel), sel)
end

-- custom-query item; the query is either used verbatim (it contains {text})
-- or gets the text appended after a separator
local function custom_item(query)
  return { name = "custom query", desc = "", key = "a", output = "replace",
    prompt = query:find("{text}", 1, true) and query
      or (query .. "\n\n--- TEXT ---\n{text}") }
end

-- ask with a free-form query; visual = selection, normal = paragraph
function M.ask_custom(query)
  if not query or query == "" then
    notify("empty query")
    return
  end
  local item = custom_item(query)
  if visual_active() then
    run_on_selection(item)
  else
    apply_paragraph(item)
  end
end

-- opfunc for the operator mappings; M._op_action holds the action name or
-- "custom:<query>"
function M._opfunc()
  local what = M._op_action
  local item = what:match("^custom:(.*)$") and custom_item(what:sub(9)) or find_action(what)
  if not item then
    return
  end
  local srow = vim.fn.line("'[")
  local erow = vim.fn.line("']")
  local scol = vim.fn.col("'[") - 1
  local ecol = vim.fn.col("']")
  local sel = { buf = vim.api.nvim_get_current_buf(), srow = srow, scol = scol,
    erow = erow, ecol = ecol, snapshot = lines_between(srow, erow) }
  local text = selection_text(sel)
  if text == "" then
    notify("the selected text is empty")
    return
  end
  M.run(item, text, sel)
end

-- operator mapping factory: <leader>z<key>{motion}
local function operator_map(what)
  return function()
    M._op_action = what
    vim.go.operatorfunc = "v:lua.require'aipaste'._opfunc"
    return "g@"
  end
end

-- open the query input box; afterwards the query applies to the selection
-- captured before the input (visual mode ends when the input opens), or in
-- normal mode to a motion the user types next
function M.input_custom()
  local captured = visual_active() and capture_selection() or nil
  if captured then -- leave visual before the input box steals focus
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true),
      "nx", false)
  end
  vim.ui.input({ prompt = "AI query: " }, function(query)
    if not query or query == "" then
      return
    end
    vim.schedule(function()
      if captured then
        run_on_selection(custom_item(query), captured)
      else
        M._op_action = "custom:" .. query
        vim.go.operatorfunc = "v:lua.require'aipaste'._opfunc"
        vim.api.nvim_feedkeys("g@", "nx", false)
      end
    end)
  end)
end

-- ---------------------------------------------------------------------------
-- telescope pickers
-- ---------------------------------------------------------------------------
local function telescope_actions(captured)
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local telescope_actions_mod = require("telescope.actions")
  local state = require("telescope.actions.state")

  -- a selection active when the picker opens survives the picker round trip
  captured = captured or (visual_active() and capture_selection() or nil)
  if captured then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true),
      "nx", false)
  end

  local entries = {}
  for _, item in ipairs(prompts() or {}) do
    entries[#entries + 1] = item
  end
  entries[#entries + 1] = { name = "__custom__", desc = "ask the AI anything (input box)" }

  pickers.new({}, {
    prompt_title = "AI paste action",
    finder = finders.new_table({
      results = entries,
      entry_maker = function(e)
        return {
          value = e,
          display = ("%s (%s)"):format(e.name, e.desc),
          ordinal = e.name .. " " .. e.desc,
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      local function run(prompt_buf)
        local entry = state.get_selected_entry(prompt_buf)
        telescope_actions_mod.close(prompt_buf)
        if not entry then
          return
        end
        if entry.value.name == "__custom__" then
          M.input_custom()
        elseif captured then
          run_on_selection(entry.value, captured)
        else
          apply_paragraph(entry.value)
        end
      end
      telescope_actions_mod.select_default:replace(run)
      map({ "i", "n" }, "<C-q>", run)
      return true
    end,
  }):find()
end

-- annotate: local / KIT (internal) / free / hosted
local function model_annotation(id)
  if id:find("local", 1, true) then
    return "local"
  elseif id:find("extern", 1, true) then
    return "hosted"
  elseif id:match("^kit/") then
    return "KIT"
  elseif id:match("^opencode/") and id:find("-free$") then
    return "free"
  end
  return "hosted"
end

local function telescope_models()
  local res = vim.fn.system({ "opencode", "models" })
  if vim.v.shell_error ~= 0 or res == "" then
    notify("cannot list models (opencode models failed)", vim.log.levels.ERROR)
    return
  end
  local current = vim.g.aipaste_model or DEFAULT_MODEL
  local models = {}
  for line in (res .. "\n"):gmatch("([^\n]*)\n") do
    line = (line:gsub("%s+$", ""))
    if line ~= "" then
      models[#models + 1] = { id = line, annotation = model_annotation(line) }
    end
  end
  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local telescope_actions_mod = require("telescope.actions")
  local state = require("telescope.actions.state")

  local function select(prompt_buf)
    local entry = state.get_selected_entry(prompt_buf)
    telescope_actions_mod.close(prompt_buf)
    if entry then
      vim.g.aipaste_model = entry.value.id
      notify(("model set to %s [%s] for this session"):format(
        entry.value.id, entry.value.annotation), vim.log.levels.INFO)
    end
  end
  pickers.new({}, {
    prompt_title = "AI paste model",
    finder = finders.new_table({
      results = models,
      entry_maker = function(m)
        return {
          value = m,
          display = ("%s%s [%s]"):format(m.id, m.id == current and " *" or "", m.annotation),
          ordinal = m.id,
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    attach_mappings = function(prompt_bufnr, map)
      telescope_actions_mod.select_default:replace(select)
      map({ "i", "n" }, "<C-q>", select)
      return true
    end,
  }):find()
end

-- ---------------------------------------------------------------------------
-- setup
-- ---------------------------------------------------------------------------
function M.complete_actions(arglead)
  local names = vim.tbl_map(function(i) return i.name end, prompts() or {})
  return vim.tbl_filter(function(n) return n:find(arglead, 1, true) == 1 end, names)
end

function M.setup()
  local map = vim.keymap.set
  local opts = { silent = true }

  local function zmap(key, name, desc)
    -- visual: apply to the selection; normal: operator (apply to a motion)
    map("x", "<leader>z" .. key, function() M.apply(name) end,
      vim.tbl_extend("force", opts, { desc = desc .. " (selection)" }))
    map("n", "<leader>z" .. key, operator_map(name),
      vim.tbl_extend("force", opts, { expr = true, desc = desc .. " {motion}" }))
  end

  local items = prompts()
  if not items then
    return -- notifications already raised; no mappings without actions
  end
  for _, item in ipairs(items) do
    if item.key ~= "" then
      zmap(item.key, item.name, item.desc)
    end
  end

  map({ "n", "x" }, "<leader>zz", telescope_actions,
    vim.tbl_extend("force", opts, { desc = "AI paste: pick action" }))
  map("n", "<leader>zM", telescope_models,
    vim.tbl_extend("force", opts, { desc = "AI paste: pick model" }))
  map({ "n", "x" }, "<leader>za", function() M.input_custom() end,
    vim.tbl_extend("force", opts, { desc = "AI paste: custom query (input box)" }))
  map("n", "<leader>zr", function()
    vim.g.aipaste_use_session = not vim.g.aipaste_use_session
    notify(vim.g.aipaste_use_session
      and "session mode ON (uses the newest opencode session of this folder/repo)"
      or "session mode OFF (standalone archived runs)", vim.log.levels.INFO)
  end, vim.tbl_extend("force", opts, { desc = "AI paste: toggle running-session mode" }))
  map("n", "<leader>z?", function()
    notify(("model: %s | %s"):format(vim.g.aipaste_model or DEFAULT_MODEL,
      vim.g.aipaste_use_session and "running-session mode" or "standalone mode"),
      vim.log.levels.INFO)
  end, vim.tbl_extend("force", opts, { desc = "AI paste: show settings" }))

  vim.api.nvim_create_user_command("AIPaste", function(cmd)
    if cmd.args ~= "" then
      local item = find_action(cmd.args)
      if not item then
        return
      end
      if cmd.range > 0 then -- explicit line range (also from visual mode)
        local sel = capture_range(cmd.line1, cmd.line2)
        M.run(item, selection_text(sel), sel)
      elseif visual_active() then
        run_on_selection(item)
      else
        apply_paragraph(item)
      end
      return
    end
    -- picker; an active selection or '<,'> range is carried through
    telescope_actions(cmd.range > 0 and capture_range(cmd.line1, cmd.line2) or nil)
  end, { nargs = "?", range = true, complete = function(arglead)
    return M.complete_actions(arglead)
  end, desc = "AI Advanced Paste action" })

  vim.api.nvim_create_user_command("AIPasteCustom", function(cmd)
    if cmd.range > 0 then -- e.g. invoked from visual mode (:'<,'>AIPasteCustom)
      run_on_selection(custom_item(cmd.args), capture_range(cmd.line1, cmd.line2))
    else
      M.ask_custom(cmd.args)
    end
  end, { nargs = "+", range = true, desc = "AI Advanced Paste with a custom query" })

  vim.api.nvim_create_user_command("AIModel", function(cmd)
    if cmd.args ~= "" then
      vim.g.aipaste_model = cmd.args
      notify(("model set to %s for this session"):format(cmd.args), vim.log.levels.INFO)
    else
      telescope_models()
    end
  end, { nargs = "?", desc = "AI paste model (default: fast KIT model)" })

  vim.api.nvim_create_user_command("AIPasteSession", function(cmd)
    if cmd.args == "on" then
      vim.g.aipaste_use_session = true
    elseif cmd.args == "off" then
      vim.g.aipaste_use_session = false
    else
      vim.g.aipaste_use_session = not vim.g.aipaste_use_session
    end
    notify(("session mode %s"):format(vim.g.aipaste_use_session and "ON" or "OFF"),
      vim.log.levels.INFO)
  end, { nargs = "?", complete = function() return { "on", "off" } end,
    desc = "AI paste: use the running opencode session of this folder/repo" })
end

return M
