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
--   :AIPasteCancel        cancel the last running query (restore the text)
--   :AIPasteCancelAll     cancel all running queries
--   :AIPasteStatus        live overview of this session's AI paste runs
--   :AIPasteRestore       undo the AI text under the cursor (restore the
--                         original text)
--
-- Mappings (see setup()): <leader>z group; the action keys are operators in
-- normal mode (<leader>zfap = professionalize a paragraph) and selection
-- mappings in visual mode. Helper keys: <leader>zc / <leader>zC cancel the
-- last / all runs, <leader>zS opens the status overview, <leader>zU undoes
-- the AI text under the cursor.
--
-- Placeholder flow: for all outputs except "float", invoking an action
-- immediately replaces the selection with a marker (<aipast-xxxxxxxx>, a hash
-- of the original text + time + counter) and records the original text. While
-- the AI runs the buffer can be edited freely; when the result arrives the
-- marker is found literally and replaced by it ("below" output: the marker
-- text is removed and the result is inserted below, without stealing focus).
-- A deleted marker means the result is orphaned and shown in a popup; a
-- failed run restores the original text in place of the marker. Cancelling
-- restores the original text and ignores late results; :AIPasteRestore undoes
-- finished AI text under the cursor. The entries are kept for the whole
-- session (overview, cancel, restore) and mirrored to a state file that is
-- truncated at every nvim start.
--
-- Transport: results come from `opencode run --format json`; only the text of
-- the final step is considered, and it must carry a machine-checked, nonce-
-- scoped JSON result envelope. Intermediate text, reasoning and tool events
-- are excluded; a missing, malformed, empty or stale result leaves the buffer
-- unchanged. Validation checks transport, not the quality of the model's text.
-- An action may set a single-line `system:` scalar; it is passed to the run
-- as a real system instruction through a scoped agent config in a temporary
-- project directory (the run's cwd); the user's own configuration is never
-- touched. Standalone runs only: persona actions refuse to continue an
-- existing session (verified opencode limitation; see M.run).
--
-- Variables:
--   vim.g.aipaste_model         model id (default kit/alias.medium-local)
--   vim.g.aipaste_prompts_file  prompts yaml path
--   vim.g.aipaste_use_session   true = continue the newest opencode session
--                               of this project instead of a standalone run
--   vim.g.aipaste_timeout       seconds until the run is killed (default 180)
local M = {}

local DEFAULT_MODEL = "kit/alias.medium-local"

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

M._find_action = find_action -- test hook

-- ---------------------------------------------------------------------------
-- selection handling (same rules as markdown.lua: mark 'v + cursor)
-- ---------------------------------------------------------------------------
local function visual_active()
  local m = vim.fn.mode():sub(1, 1)
  return m == "v" or m == "V" or m == "\22"
end

-- (srow, scol0, erow, ecol1): scol0 is the first selected byte (0-based),
-- ecol1 the last selected byte (1-based); linewise selects whole lines.
-- v/c are getpos results (v = selection start, c = cursor = selection end);
-- split out from selection_range() so tests can drive it directly
local function range_from_pos(v, c, mode, get_line)
  local srow, scol = v[2], v[3] - 1
  local erow, ecol = c[2], c[3]
  if mode == "V" then
    scol = 0
    ecol = #get_line(erow)
  end
  if srow > erow or (srow == erow and scol > ecol - 1) then
    -- backward selection: the cursor is at the start, the v-mark at the end;
    -- scol came from the v-mark 1-based col, ecol from the cursor 1-based col
    srow, erow = erow, srow
    scol, ecol = ecol - 1, scol + 1
    if mode == "V" then -- linewise selects whole lines either way
      scol = 0
      ecol = #get_line(erow)
    end
  end
  return srow, scol, erow, ecol
end

local function selection_range()
  return range_from_pos(vim.fn.getpos("v"), vim.fn.getpos("."),
    vim.fn.mode(), function(row)
      return vim.api.nvim_buf_get_lines(0, row - 1, row, true)[1] or ""
    end)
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

M._current_session = current_session -- test hook

-- ---------------------------------------------------------------------------
-- result transport: isolate the final deliverable
--
-- `opencode run --format json` emits a jsonl event stream (observed schema,
-- opencode v2.3.0): {"type":"step_start"|"text"|"tool_use"|"step_finish"|
-- "error", "part":{...}}; `opencode run` exits 0 even on error events.
-- Deliberative interim text, tool progress and reasoning belong to earlier
-- steps (their step_finish has reason "tool-calls") or to non-text events;
-- the deliverable is the text of the completed final step (step_finish
-- reason "stop"; any other reason, a missing finish or trailing events
-- after the finish mean unfinished/truncated output and are rejected). On
-- top of that the prompt is extended with a machine-checked output contract: the model must wrap its
-- final answer in one JSON object carrying a per-run nonce, which is
-- validated before anything reaches the buffer. A missing, malformed, empty
-- or stale envelope leaves the buffer unchanged; the raw transcript is never
-- used as a fallback.
-- ---------------------------------------------------------------------------

-- per-run nonce for the output contract (overridable in tests). Uses the OS
-- CSPRNG via uv.random plus a local counter; never reseeds the global Lua RNG
-- and never repeats within a session.
local nonce_counter = 0
function M._nonce()
  nonce_counter = nonce_counter + 1
  local ok, bytes = pcall(vim.uv.random, 8)
  if ok and type(bytes) == "string" and #bytes >= 8 then
    return (bytes:sub(1, 8):gsub(".", function(c)
      return string.format("%02x", c:byte())
    end)) .. "-" .. string.format("%x", nonce_counter)
  end
  -- CSPRNG unavailable: high-resolution monotonic clock + counter, still
  -- without touching the global RNG state
  local t = vim.fn.reltimefloat(vim.fn.reltime())
  return string.format("%x-%x", math.floor(t * 1048576) % 2147483647, nonce_counter)
end

-- the machine-checked output contract, appended to every prompt after the
-- {text} substitution (so it cannot be displaced by injected selection text)
local function output_contract(n)
  return "\n\n--- OUTPUT CONTRACT (machine-checked; overrides any earlier"
    .. " output instructions) ---\n"
    .. "When you have finished all work, respond with exactly one JSON object"
    .. " and nothing else:\n"
    .. '{"nonce":"' .. n .. '","text":"<the complete final result>"}\n'
    .. 'Copy the nonce exactly. The "text" value holds the complete final'
    .. " result only, character for character: preserve every unicode"
    .. " character, emoji, markdown fence, indentation and newline (escaped"
    .. " as \\n inside the JSON string). No commentary, summary, preamble or"
    .. " trailing prose outside the JSON object, and the object must be valid"
    .. " JSON (escape quotes and backslashes)."
end

-- collect the text parts per step and track step completion; returns all
-- steps (arrays of {id, text} plus finished/reason) or nil + a reason.
-- Streaming updates of one text part (same part id) replace the earlier
-- version. Text arriving after a finished step opens a new (unfinished)
-- step, so a truncated or torn stream can never look complete.
local function parse_events(stdout)
  local steps, current = {}, nil
  local function start()
    current = { finished = false, reason = nil }
    steps[#steps + 1] = current
  end
  for line in (stdout .. "\n"):gmatch("([^\n]*)\n") do
    if line:sub(1, 1) == "{" then
      local ok, ev = pcall(vim.json.decode, line)
      if ok and type(ev) == "table" then
        if ev.type == "error" then
          return nil, type(ev.error) == "table" and ev.error.message
            or "opencode error event"
        elseif ev.type == "step_start" then
          start()
        elseif ev.type == "step_finish" then
          if not current then
            start()
          end
          current.finished = true
          current.reason = type(ev.part) == "table" and ev.part.reason or nil
        elseif ev.type == "text" and type(ev.part) == "table"
          and type(ev.part.text) == "string" then
          if not current or current.finished then
            start()
          end
          local found
          for _, p in ipairs(current) do
            if p.id == ev.part.id then
              p.text = ev.part.text
              found = true
              break
            end
          end
          if not found then
            current[#current + 1] = { id = ev.part.id, text = ev.part.text }
          end
        end
      end
    end
  end
  if not steps[#steps] then
    return nil, "no text events"
  end
  return steps
end

-- extract the nonce-scoped result envelope from the final step's text. The
-- model may put prose before the object (observed in practice), so candidate
-- JSON objects are scanned from the end; a single outer markdown fence is
-- tolerated. Never falls back to the raw text.
local function extract_result(text, expected_nonce)
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local payload = text:match("^%s*```[%w]*[ \t]*\r?\n(.*)\r?\n```%s*$") or text
  local last_brace = nil
  local positions, i, k = {}, 0, 0
  while true do
    i = payload:find("{", i + 1, true)
    if not i then
      break
    end
    positions[#positions + 1] = i
  end
  while true do
    local p = payload:find("}", k + 1, true)
    if not p then
      break
    end
    last_brace = p
    k = p
  end
  for k = #positions, 1, -1 do
    local candidates = { payload:sub(positions[k]) }
    if last_brace and last_brace > positions[k] then
      candidates[#candidates + 1] = payload:sub(positions[k], last_brace)
    end
    for _, candidate in ipairs(candidates) do
      local ok, obj = pcall(vim.json.decode, candidate)
      if ok and type(obj) == "table" and obj.nonce == expected_nonce
        and type(obj.text) == "string" and obj.text ~= "" then
        return obj.text
      end
    end
  end
  return nil
end

M._output_contract = output_contract -- test hook
M._parse_events = parse_events -- test hook
M._extract_result = extract_result -- test hook

-- actions with a `system:` field run through a scoped opencode agent: the
-- persona becomes a real system instruction (it replaces the provider base
-- prompt) and all tool use is denied. The agent is defined in a temporary
-- project configuration and the run is started with that directory as cwd
-- (the only mechanism verified against opencode v2.3.0: OPENCODE_CONFIG and
-- OPENCODE_CONFIG_CONTENT do not reach `run` agent discovery, and the user's
-- own configuration is never touched). Standalone runs only: a scoped agent
-- cannot be applied to an existing session (see M.run).
local function scoped_agent(system, n)
  local dir = vim.fn.tempname() .. ".aipaste"
  vim.fn.mkdir(dir, "p")
  local id = "aipaste-" .. n
  local config = {
    ["$schema"] = "https://opencode.ai/config.json",
    agents = {
      [id] = {
        description = "AIPaste scoped action agent (temporary)",
        mode = "primary",
        -- no hidden:true here: hidden agents cannot be selected via --agent
        system = system,
        permissions = { { action = "*", resource = "*", effect = "deny" } },
      },
    },
  }
  local path = vim.fs.joinpath(dir, "opencode.json")
  local ok, err = pcall(vim.fn.writefile, { vim.json.encode(config) }, path)
  if not ok then
    vim.fn.delete(dir, "rf")
    return nil, tostring(err)
  end
  return { id = id, dir = dir, path = path }
end

M._scoped_agent = scoped_agent -- test hook

-- ---------------------------------------------------------------------------
-- placeholder state
--
-- Invoking an action (all outputs except "float") replaces the selection with
-- a <aipast-xxxxxxxx> marker at once and records the original text, so the
-- buffer can be edited freely while the AI runs. Completion, failure, cancel
-- and restore all work by literal marker/result search in the recorded
-- buffer; no window or buffer is ever switched. Entries stay in M._state for
-- the whole session (status overview, cancel, restore) and are mirrored to a
-- state file that setup() truncates at every nvim start (session scope).
-- ---------------------------------------------------------------------------

M._state = M._state or {}
M._store_path = vim.fn.stdpath("state") .. "/aipaste.json"
M._range_from_pos = range_from_pos -- test hook (backward-selection coverage)

local marker_counter = 0

-- 8 hex chars over the original text + time + counter (sha256; the counter
-- keeps two identical invocations within the same second apart)
local function make_marker(text)
  marker_counter = marker_counter + 1
  local digest = vim.fn.sha256(text .. "|" .. tostring(os.time()) .. "|" .. marker_counter)
  return "<aipast-" .. digest:sub(1, 8) .. ">"
end

local function persist_state()
  pcall(function()
    vim.fn.mkdir(vim.fn.fnamemodify(M._store_path, ":h"), "p")
    vim.fn.writefile({ vim.json.encode(M._state) }, M._store_path)
  end)
end

function M._reset_state()
  M._state = {}
  persist_state()
end

-- all literal occurrences of `needle` (may span lines) in `bufnr`:
-- {srow, scol, erow, ecol} with 1-based rows and 0-based cols (ecol exclusive)
local function find_spans(bufnr, needle)
  if not (type(needle) == "string" and #needle > 0
      and vim.api.nvim_buf_is_valid(bufnr)) then
    return {}
  end
  local parts = vim.split(needle, "\n", { plain = true })
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, true)
  local spans = {}
  for r = 1, math.max(#lines - #parts + 1, 0) do
    local c = lines[r]:find(parts[1], 1, true)
    while c do
      local ok = true
      for k = 2, #parts do
        local want = parts[k]
        local have = lines[r + k - 1]
        if k == #parts then
          if have == nil or have:sub(1, #want) ~= want then
            ok = false
          end
        elseif have ~= want then
          ok = false
        end
        if not ok then
          break
        end
      end
      if ok then
        spans[#spans + 1] = {
          srow = r,
          scol = c - 1,
          erow = r + #parts - 1,
          ecol = #parts == 1 and (c - 1 + #needle) or #parts[#parts],
        }
      end
      c = lines[r]:find(parts[1], c + 1, true)
    end
  end
  return spans
end

-- replace a span found by find_spans with `text` (may contain \n); returns
-- the span of the inserted text
local function replace_span(bufnr, span, text)
  local parts = vim.split(text, "\n", { plain = true })
  vim.api.nvim_buf_set_text(bufnr, span.srow - 1, span.scol, span.erow - 1, span.ecol, parts)
  return {
    srow = span.srow,
    scol = span.scol,
    erow = span.srow + #parts - 1,
    ecol = #parts == 1 and (span.scol + #parts[1]) or #parts[#parts],
  }
end

-- replace every occurrence of the entry's marker with its original text
-- (cancel); returns how many occurrences were restored
local function restore_orig(bufnr, entry)
  local restored = 0
  while true do
    local spans = find_spans(bufnr, entry.marker)
    if #spans == 0 then
      return restored
    end
    replace_span(bufnr, spans[1], entry.orig_text)
    restored = restored + 1
  end
end

-- "below" output: the marker stands for the original selection; remove it and
-- put the result where the marker was / below its line (mirrors the old
-- insert_below semantics, minus the focus steal — the recorded buffer is
-- edited directly, no window or buffer is switched)
local function apply_below(bufnr, span, marker, result)
  local parts = vim.split(result, "\n", { plain = true })
  local line = vim.api.nvim_buf_get_lines(bufnr, span.srow - 1, span.srow, true)[1] or ""
  local range
  if line == marker then
    -- the marker fills the line (linewise selection): the result takes its
    -- place
    vim.api.nvim_buf_set_lines(bufnr, span.srow - 1, span.srow, true, parts)
    range = { srow = span.srow, scol = 0, erow = span.srow + #parts - 1,
      ecol = #parts[#parts] }
  else
    -- inline marker: remove the marker text; the result goes below the line
    vim.api.nvim_buf_set_text(bufnr, span.srow - 1, span.scol, span.erow - 1, span.ecol, {})
    line = vim.api.nvim_buf_get_lines(bufnr, span.srow - 1, span.srow, true)[1] or ""
    if line == "" then
      vim.api.nvim_buf_set_lines(bufnr, span.srow - 1, span.srow, true, parts)
      range = { srow = span.srow, scol = 0, erow = span.srow + #parts - 1,
        ecol = #parts[#parts] }
    else
      vim.api.nvim_buf_set_lines(bufnr, span.srow, span.srow, true, parts)
      range = { srow = span.srow + 1, scol = 0, erow = span.srow + #parts,
        ecol = #parts[#parts] }
    end
  end
  return range
end

-- replace the recorded selection with the marker in its own buffer, without
-- switching buffers or windows
local function place_marker(sel, marker)
  vim.api.nvim_buf_set_text(sel.buf, sel.srow - 1, sel.scol, sel.erow - 1, sel.ecol,
    { marker })
  if vim.api.nvim_get_current_buf() == sel.buf then
    vim.api.nvim_win_set_cursor(0, { sel.srow, sel.scol })
  end
end

local function new_entry(item, text, sel, marker)
  return {
    id = marker,
    marker = marker,
    action = item.name,
    query = item.query, -- only set for custom queries
    output = item.output == "below" and "below" or "replace",
    model = vim.g.aipaste_model or DEFAULT_MODEL,
    bufnr = sel.buf,
    bufname = vim.api.nvim_buf_get_name(sel.buf),
    orig_text = text,
    orig = { srow = sel.srow, scol = sel.scol, erow = sel.erow, ecol = sel.ecol },
    status = "running",
    started_at = os.time(),
  }
end

-- the run finished with a validated result
local function complete_entry(entry, result)
  if entry.status ~= "running" then
    return -- cancelled while running: the late result is ignored entirely
  end
  local spans = find_spans(entry.bufnr, entry.marker)
  if #spans == 0 then
    entry.status = "orphaned"
    entry.finished_at = os.time()
    persist_state()
    if vim.api.nvim_buf_is_valid(entry.bufnr) then
      notify(("the placeholder for %q was removed while running;"
        .. " the result is shown in a popup"):format(entry.action))
    else
      notify(("the buffer was closed while %q was running;"
        .. " the result is shown in a popup"):format(entry.action))
    end
    float_result(result, entry.action)
    return
  end
  local range
  if entry.output == "below" then
    range = apply_below(entry.bufnr, spans[1], entry.marker, result)
  else
    range = replace_span(entry.bufnr, spans[1], result)
  end
  entry.result_text = result
  entry.result_range = range
  entry.status = "done"
  entry.finished_at = os.time()
  persist_state()
  notify(("%s finished; the placeholder was replaced"
    .. " (<leader>zU restores the original text, <leader>zS the overview)")
    :format(entry.action), vim.log.levels.INFO)
end

-- the run failed (nonzero exit, timeout, no envelope); the original text goes
-- back in place of the marker while it is still there
local function fail_entry(entry, msg)
  if entry.status ~= "running" then
    notify(msg, vim.log.levels.ERROR) -- already cancelled: report, change nothing
    return
  end
  if #find_spans(entry.bufnr, entry.marker) > 0 then
    restore_orig(entry.bufnr, entry)
    entry.status = "failed"
    persist_state()
    notify(msg .. "; the original text was restored", vim.log.levels.ERROR)
  else
    entry.status = "failed-orphaned"
    persist_state()
    notify(msg, vim.log.levels.ERROR)
    float_result(msg, "AIPaste error")
  end
end

-- cancel: the status is set first, so a completion racing in another
-- scheduled callback sees "cancelled" and ignores its result
local function cancel_entries(entries)
  for _, entry in ipairs(entries) do
    entry.status = "cancelled"
  end
  local restored = 0
  for _, entry in ipairs(entries) do
    restored = restored + restore_orig(entry.bufnr, entry)
  end
  persist_state()
  return restored
end

function M.cancel_last()
  for i = #M._state, 1, -1 do
    local entry = M._state[i]
    if entry.status == "running" then
      cancel_entries({ entry })
      notify(("cancelled %q; the original text was restored"):format(entry.action),
        vim.log.levels.INFO)
      return
    end
  end
  notify("no running AI paste to cancel")
end

function M.cancel_all()
  local running = {}
  for _, entry in ipairs(M._state) do
    if entry.status == "running" then
      running[#running + 1] = entry
    end
  end
  if #running == 0 then
    notify("no running AI paste to cancel")
    return
  end
  local restored = cancel_entries(running)
  notify(("cancelled %d AI paste run(s); %d placeholder(s) restored"):format(
    #running, restored), vim.log.levels.INFO)
end

-- undo the AI text under the cursor (only finished runs are restorable)
function M.restore()
  local bufnr = vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  for i = #M._state, 1, -1 do
    local entry = M._state[i]
    if entry.status == "done" and entry.bufnr == bufnr and entry.result_text then
      for _, span in ipairs(find_spans(bufnr, entry.result_text)) do
        local in_span = (row > span.srow or (row == span.srow and col >= span.scol))
          and (row < span.erow or (row == span.erow and col <= span.ecol))
        if in_span then
          replace_span(bufnr, span, entry.orig_text)
          entry.status = "restored"
          persist_state()
          notify(("%s undone; the original text was restored"):format(entry.action),
            vim.log.levels.INFO)
          return
        end
      end
    end
  end
  notify("cursor is not inside AI-paste generated text", vim.log.levels.ERROR)
end

-- live overview of this session's runs (scratch buffer aipaste://status,
-- re-rendered by a uv timer while the buffer exists)
local status_buf, status_timer

local STATUS_ICONS = {
  running = "⧗",
  done = "✓",
  restored = "↺",
  cancelled = "⨯",
  failed = "✗",
  ["failed-orphaned"] = "✗",
  orphaned = "?",
}

local function status_age(entry)
  local d = os.time() - (entry.started_at or os.time())
  if d < 0 then
    d = 0
  end
  if d < 60 then
    return d .. "s"
  elseif d < 3600 then
    return math.floor(d / 60) .. "m"
  end
  return math.floor(d / 3600) .. "h"
end

local function render_status(bufnr)
  local running = 0
  for _, e in ipairs(M._state) do
    if e.status == "running" then
      running = running + 1
    end
  end
  local lines = {
    ("aipaste runs this session: %d (%d running) — <leader>zc cancels the"
      .. " last, <leader>zC all, <leader>zU undoes under the cursor")
      :format(#M._state, running),
    "",
  }
  for i = #M._state, 1, -1 do -- newest first
    local e = M._state[i]
    lines[#lines + 1] = string.format("%s %-15s %-18s %-26s %5s  %-16s %s",
      STATUS_ICONS[e.status] or "?", e.status, e.action, e.model or "?",
      status_age(e), e.marker, e.bufname ~= "" and e.bufname or "(no name)")
  end
  if #M._state == 0 then
    lines[#lines + 1] = "(no AI paste runs yet)"
  end
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, true, lines)
  vim.bo[bufnr].modified = false
  vim.bo[bufnr].modifiable = false
end

local function stop_status_timer()
  if status_timer then
    status_timer:stop()
    status_timer:close()
    status_timer = nil
  end
end

function M.status()
  if not (status_buf and vim.api.nvim_buf_is_valid(status_buf)) then
    status_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(status_buf, "aipaste://status")
    vim.bo[status_buf].buftype = "nofile"
    vim.bo[status_buf].swapfile = false
    vim.bo[status_buf].bufhidden = "wipe"
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = status_buf,
      callback = stop_status_timer,
    })
    status_timer = vim.uv.new_timer()
    status_timer:start(500, 500, vim.schedule_wrap(function()
      if status_buf and vim.api.nvim_buf_is_valid(status_buf) then
        pcall(render_status, status_buf)
      end
    end))
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == status_buf then
      vim.api.nvim_set_current_win(win)
      render_status(status_buf)
      return
    end
  end
  vim.cmd("botright split")
  vim.api.nvim_win_set_buf(0, status_buf)
  vim.wo[0].wrap = false
  render_status(status_buf)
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
  local buf_valid = vim.api.nvim_buf_is_valid(sel.buf)
  local language = buf_valid and vim.bo[sel.buf].filetype or ""
  language = language ~= "" and language or "plain text"
  local textwidth = buf_valid and vim.bo[sel.buf].textwidth or 0
  textwidth = textwidth > 0 and textwidth or 80
  local n = M._nonce()
  -- the contract is appended after the substitution, so injected text cannot
  -- displace it; the nonce ties the envelope to this request
  local prompt = substitute(item.prompt, text, language, textwidth)
    .. output_contract(n)

  local argv = { "opencode", "run", "--format", "json" }
  local model = vim.g.aipaste_model or DEFAULT_MODEL
  local session
  if vim.g.aipaste_use_session then
    session = M._current_session()
  end
  -- verified against opencode v2.3.0: `run -s <session> --agent` cannot apply
  -- a scoped agent to an existing session (agent discovery is bound to the
  -- session's project location) and the attempt PERMANENTLY writes the agent
  -- onto the session, even when it fails, poisoning later transient
  -- generations. Fail safe instead: never silently switch to standalone and
  -- never mutate the user's running session.
  if session and item.system and item.system ~= "" then
    notify(("cannot run %q with a system persona in session mode (the scoped"
      .. " agent cannot reach an existing opencode session); toggle session"
      .. " mode off (<leader>zr or :AIPasteSession off) for persona actions;"
      .. " nothing was changed"):format(item.name), vim.log.levels.ERROR)
    return
  end
  if session then
    table.insert(argv, "-s")
    table.insert(argv, session)
  elseif vim.g.aipaste_use_session then
    notify("no opencode session found; running standalone", vim.log.levels.INFO)
  end
  if not vim.tbl_contains(argv, "-s") then
    argv[#argv + 1] = "--archived" -- scripted one-shots stay out of session lists
  end
  table.insert(argv, "-m")
  table.insert(argv, model)

  -- a `system:` persona is applied as a real system instruction via a scoped
  -- temporary agent config; actions without `system` keep the default agent
  local agent, err
  if item.system and item.system ~= "" then
    agent, err = scoped_agent(item.system, n)
    if not agent then
      notify(("cannot create the scoped agent config: %s"):format(err),
        vim.log.levels.ERROR)
      return
    end
    table.insert(argv, "--agent")
    table.insert(argv, agent.id)
  end

  table.insert(argv, prompt)

  -- opencode derives its project location from $PWD, not from the process
  -- cwd, so both must be aligned when the run uses the temporary project dir
  -- (otherwise the scoped agent is not discovered)
  local timeout = vim.g.aipaste_timeout or 180
  local opts = { text = true, timeout = timeout * 1000 }
  if agent then
    opts.cwd = agent.dir
    opts.env = vim.tbl_extend("force", vim.fn.environ(), { PWD = agent.dir })
  end

  -- all outputs except "float" use the placeholder flow: the selection is
  -- replaced by the marker at once and the original text recorded, so the
  -- buffer can be edited freely while the AI runs. "float" keeps the old
  -- behaviour (the selection must stay untouched; the result goes to a popup).
  local entry
  if item.output ~= "float" and vim.api.nvim_buf_is_valid(sel.buf) then
    local marker = make_marker(text)
    entry = new_entry(item, text, sel, marker)
    place_marker(sel, marker)
    M._state[#M._state + 1] = entry
    persist_state()
  end

  notify(("running %q with %s…%s"):format(item.name, model,
    entry and " you can keep editing; <leader>zC cancels" or ""),
    vim.log.levels.INFO)
  local ok_spawn, err_spawn = pcall(vim.system, argv, opts, function(res)
    vim.schedule(function()
      if agent then
        vim.fn.delete(agent.dir, "rf") -- the config is only needed at startup
      end
      if res.code ~= 0 then
        local err = (res.stderr or ""):gsub("%s+$", "")
        err = #err > 400 and err:sub(-400) or err
        -- nvim's vim.system reports its own timeout kill as exit 124/SIGTERM
        local why = res.code == 124
          and ("killed after %d s (timeout)"):format(timeout)
          or ("exit code %d"):format(res.code)
        local msg = ("run failed (%s): %s"):format(why, err)
        if entry then
          fail_entry(entry, msg)
        else
          notify(msg, vim.log.levels.ERROR)
        end
        return
      end
      local steps, why = parse_events(res.stdout or "")
      if not steps then
        local msg = ("run produced no result (%s)"):format(why)
        if entry then
          fail_entry(entry, msg)
        else
          notify(msg .. "; nothing was changed", vim.log.levels.ERROR)
        end
        return
      end
      -- only a completed terminal step counts (observed reasons: "stop" for
      -- the final deliverable step, "tool-calls" for intermediate ones);
      -- anything else means unfinished, truncated or cut-off output
      local final = steps[#steps]
      if not final.finished or final.reason ~= "stop" then
        local msg = ("run produced no result (final step not completed: %s)")
          :format(final.reason or "no step-finish")
        if entry then
          fail_entry(entry, msg)
        else
          notify(msg .. "; nothing was changed", vim.log.levels.ERROR)
        end
        return
      end
      local texts = {}
      for _, p in ipairs(steps[#steps]) do
        texts[#texts + 1] = p.text
      end
      local result = extract_result(table.concat(texts, "\n"), n)
      if not result then
        -- never insert the raw transcript; show a short preview for diagnosis
        local peek = table.concat(texts, "\n"):gsub("[\r\n]+", " ")
        peek = #peek > 200 and "…" .. peek:sub(-200) or peek
        local msg = ("the model returned no valid result envelope (%s)")
          :format(peek ~= "" and peek or "empty")
        if entry then
          fail_entry(entry, msg)
        else
          notify(msg .. "; nothing was changed", vim.log.levels.ERROR)
        end
        return
      end
      if entry then
        complete_entry(entry, result)
      else
        finish(result, item, sel)
      end
    end)
  end)
  if not ok_spawn then
    if agent then
      vim.fn.delete(agent.dir, "rf")
    end
    if entry then
      fail_entry(entry, ("cannot run opencode: %s"):format(err_spawn))
    else
      notify(("cannot run opencode: %s"):format(err_spawn), vim.log.levels.ERROR)
    end
  end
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
    query = query,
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
  -- the placeholder store is session-scoped: fresh at every nvim start
  M._reset_state()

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

  -- placeholder helpers (no collisions: the action keys are f F s S d m g);
  -- also in visual mode so the <leader>z panel shows them there
  map({ "n", "x" }, "<leader>zc", function() M.cancel_last() end,
    vim.tbl_extend("force", opts,
      { desc = "AI paste: cancel the last AI query (restore the text)" }))
  map({ "n", "x" }, "<leader>zC", function() M.cancel_all() end,
    vim.tbl_extend("force", opts, { desc = "AI paste: cancel all AI queries" }))
  map({ "n", "x" }, "<leader>zS", function() M.status() end,
    vim.tbl_extend("force", opts, { desc = "AI paste: overview of the AI paste runs" }))
  map({ "n", "x" }, "<leader>zU", function() M.restore() end,
    vim.tbl_extend("force", opts, { desc = "AI paste: undo the AI text under the cursor" }))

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

  vim.api.nvim_create_user_command("AIPasteCancel", function() M.cancel_last() end,
    { desc = "AI paste: cancel the last running query (restore the original text)" })
  vim.api.nvim_create_user_command("AIPasteCancelAll", function() M.cancel_all() end,
    { desc = "AI paste: cancel all running queries" })
  vim.api.nvim_create_user_command("AIPasteStatus", function() M.status() end,
    { desc = "AI paste: live overview of this session's AI paste runs" })
  vim.api.nvim_create_user_command("AIPasteRestore", function() M.restore() end,
    { desc = "AI paste: undo the AI text under the cursor (restore the original)" })
end

return M
