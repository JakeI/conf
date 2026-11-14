-- mathpreview_protocol.lua -- persistent regression suite for the kitty
-- graphics protocol lifecycle of lua/mathpreview.lua.
--
-- Uses an independent semantic decoder/simulator of the kitty graphics
-- protocol (https://sw.kovidgoyal.net/kitty/graphics-protocol/): every
-- captured control block is parsed and applied to a terminal model with
-- images, per-image placements, data lifetime and chunked uploads.  No
-- substring expectations.  Asserts the lifecycle invariant "exactly 0 or 1
-- preview-owned image placement at any instant" through
--   content -> hourglass -> content -> Sigma -> cached content -> error ->
--   clear -> cycle
-- and that an image owned by another terminal application survives every
-- transition untouched (never deleted, never freed).
--
-- Run:  nvim --headless -u NONE -i NONE -n -l tests/mathpreview_protocol.lua
-- Baseline red proof:
--   MATHPREVIEW_BASELINE=/tmp/opencode/nvim-revision-baseline/mathpreview.lua \
--     nvim --headless -u NONE -i NONE -n -l tests/mathpreview_protocol.lua
--   (the baseline path may also be passed as the first script argument)
--
-- No real servers, no network: external tools (xelatex/gs/convert/...) are
-- mocked and write synthetic PNGs.

local api = vim.api

-- ---------------------------------------------------------------------------
-- locate the module under test (real module or baseline via env/arg)
-- ---------------------------------------------------------------------------
local script = (arg and arg[0]) or "tests/mathpreview_protocol.lua"
local script_dir = script:match("^(.*)/[^/]+$") or "."
local baseline = vim.env.MATHPREVIEW_BASELINE
if not baseline and arg and arg[1] and arg[1]:match("%.lua$") then
  baseline = arg[1]
end
local module_path = baseline or (script_dir .. "/../lua/mathpreview.lua")

-- ---------------------------------------------------------------------------
-- tiny assert helpers
-- ---------------------------------------------------------------------------
local function fail(msg, level)
  error(msg, level or 2)
end
local function assert_eq(got, want, msg)
  if got ~= want then
    fail(("%s: expected %s, got %s"):format(msg or "assert_eq",
      tostring(want), tostring(got)))
  end
end
local function assert_true(got, msg)
  if not got then
    fail(msg or "assert_true failed")
  end
end

-- ---------------------------------------------------------------------------
-- synthetic PNG (IHDR dims readable by the module's png_dims) + base64
-- ---------------------------------------------------------------------------
local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
    math.floor(n / 256) % 256, n % 256)
end
local function fake_png(w, h, tag)
  return "\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(w) .. u32(h)
    .. "\8\6\0\0\0" .. u32(0) .. "IDAT" .. (tag or "x") .. "IEND"
end
local B64ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64decode(s)
  local out, buf, bits = {}, 0, 0
  for c in s:gmatch("%S") do
    if c == "=" then
      break
    end
    local v = B64ALPHA:find(c, 1, true)
    if not v then
      return nil
    end
    buf = buf * 64 + v - 1
    bits = bits + 6
    while bits >= 8 do
      bits = bits - 8
      out[#out + 1] = string.char(math.floor(buf / 2 ^ bits) % 256)
      buf = buf % 2 ^ bits
    end
  end
  return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- kitty graphics protocol simulator
-- ---------------------------------------------------------------------------
-- Semantics per the spec:
--   a=t,f=100,i=ID,m=N  store image data (chunked: payload accumulates
--                       while m=1, the m=0 chunk finalizes); transmitting
--                       with an existing id replaces its data
--   a=p,i=ID,p=PID      place; WITHOUT p (or p=0) every put creates a NEW
--                       placement; with the same (image id, placement id)
--                       pair the placement is replaced
--   a=d                 no d key: delete ALL images visible on screen
--   a=d,d=a|A           delete all placements visible on screen (uppercase
--                       additionally frees data of unreferenced images)
--   a=d,d=i|I,i=ID[,p=P] delete all images with the id (or just that
--                       placement when p is given); lowercase keeps data,
--                       uppercase frees it once unreferenced
--   d=p|P,x,y etc.      cell/row/column deletes (unsupported here -> flagged)
local Sim = {}
Sim.__index = Sim

function Sim.new()
  return setmetatable({
    images = {},      -- id -> {data, placed = {[pid] = {x,y,cols,rows}}, source}
    pending_tx = {},  -- id -> accumulated base64 of an in-flight upload
    tx_count = {},    -- id -> number of a=t commands seen for it
    violations = {},
    last_tx = nil,
    next_pid = 0,
  }, Sim)
end

function Sim:violation(msg)
  self.violations[#self.violations + 1] = msg
end

-- an image placed by ANOTHER terminal application
function Sim:inject_external(id, png)
  self.images[id] = {
    data = png, freed = false, source = "external",
    placed = { [1] = { x = 5, y = 5 } },
  }
end

function Sim:feed(data)
  local pos = 1
  while true do
    local s = data:find("\27_G", pos, true)
    if not s then
      break
    end
    -- a CUP immediately before the APC determines the placement cell
    local r, c = data:sub(pos, s - 1):match("\27%[(%d+);(%d+)H%s*$")
    if r then
      self.last_cup = { row = tonumber(r), col = tonumber(c) }
    end
    local e = data:find("\27\\", s + 3, true)
    if not e then
      self:violation("unterminated APC (missing ST)")
      break
    end
    self:command(data:sub(s + 3, e - 1))
    pos = e + 2
  end
end

function Sim:command(raw)
  local semi = raw:find(";", 1, true)
  local params = semi and raw:sub(1, semi - 1) or raw
  local payload = semi and raw:sub(semi + 1) or ""
  local p = {}
  for kv in params:gmatch("[^,]+") do
    local k, v = kv:match("^%s*([%a]+)%s*=%s*(%S*)$")
    if k then
      p[k] = v
    end
  end
  local a = p.a or ""
  if a == "t" then
    self:transmit(p, payload)
  elseif a == "p" then
    self:put(p)
  elseif a == "d" then
    self:delete(p)
  else
    self:violation("unsupported action a=" .. tostring(p.a))
  end
end

function Sim:transmit(p, payload)
  local id = tonumber(p.i)
  if not id then
    self:violation("transmit without image id")
    return
  end
  self.tx_count[id] = (self.tx_count[id] or 0) + 1
  if p.f and p.f ~= "100" then
    self:violation("transmit with unsupported format f=" .. tostring(p.f))
    return
  end
  if p.m == "1" then
    self.pending_tx[id] = (self.pending_tx[id] or "") .. payload
    return
  end
  local full = payload
  if self.pending_tx[id] then
    full = self.pending_tx[id] .. payload
    self.pending_tx[id] = nil
  end
  local img = self.images[id]
  local decoded = b64decode(full)
  if img and img.data and not img.freed and img.data ~= decoded then
    self:violation(("data overwrite of live image %d"):format(id))
  end
  if not img then
    img = { placed = {}, source = "module" }
    self.images[id] = img
  end
  img.data = decoded
  img.freed = false
  self.last_tx = id
end

function Sim:put(p)
  local id = tonumber(p.i) or self.last_tx
  if not id then
    self:violation("put without image id")
    return
  end
  local img = self.images[id]
  if not img or not img.data or img.freed then
    self:violation(("put of image %d without (live) data"):format(id))
    return
  end
  local pid = tonumber(p.p) or 0
  if pid == 0 then
    -- spec: not specifying a placement id creates ANOTHER placement
    self.next_pid = self.next_pid + 1
    pid = self.next_pid
  end
  img.placed[pid] = {
    x = tonumber(p.X) or 0, y = tonumber(p.Y) or 0,
    cols = tonumber(p.c), rows = tonumber(p.r),
    cell = self.last_cup,
  }
end

-- delete effect helper: removes placements (all or one) and frees data for
-- uppercase variants; flags any effect on an externally owned image
local function apply_delete(sim, img, id, only_pid, upper)
  if img.source == "external" then
    sim:violation(("delete command touches external image %d"):format(id))
    return -- a well-behaved module never gets here; keep model pristine
  end
  if only_pid then
    img.placed[only_pid] = nil
  else
    img.placed = {}
  end
  if upper and img.data and next(img.placed) == nil then
    img.data = nil
    img.freed = true
  end
end

function Sim:delete(p)
  local d = p.d
  local upper = d ~= nil and d:upper() == d
  local dl = d and d:lower() or nil
  if not d then
    for id, img in pairs(self.images) do
      apply_delete(self, img, id, nil, false)
    end
  elseif dl == "a" then
    for id, img in pairs(self.images) do
      apply_delete(self, img, id, nil, upper)
    end
  elseif dl == "i" then
    for idn in (p.i or ""):gmatch("%d+") do
      local id = tonumber(idn)
      local img = self.images[id]
      if img then
        apply_delete(self, img, id, p.p and tonumber(p.p) or nil, upper)
      end
    end
  else
    self:violation("unsupported delete d=" .. tostring(d))
  end
end

-- every placement of an image transmitted by the module under test
function Sim:module_placements()
  local out = {}
  for id, img in pairs(self.images) do
    if img.source == "module" then
      for pid, pl in pairs(img.placed) do
        out[#out + 1] = { id = id, pid = pid, x = pl.x, y = pl.y,
          cell = pl.cell, has_data = img.data ~= nil }
      end
    end
  end
  return out
end

function Sim:external_ok()
  for id, img in pairs(self.images) do
    if img.source == "external" then
      if img.freed or not img.data then
        return false, ("external image %d freed"):format(id)
      end
      if next(img.placed) == nil then
        return false, ("external image %d placements deleted"):format(id)
      end
    end
  end
  return true
end

function Sim:violations_str()
  return table.concat(self.violations, "; ")
end

function Sim:dump()
  local parts = {}
  for id, img in pairs(self.images) do
    local n = 0
    for _ in pairs(img.placed) do
      n = n + 1
    end
    parts[#parts + 1] = ("%s#%d(data=%s,placed=%d)"):format(img.source, id,
      tostring(img.data ~= nil), n)
  end
  return table.concat(parts, " ")
end

-- ---------------------------------------------------------------------------
-- environment mocks: external tools via vim.system + vim.fn.system
-- ---------------------------------------------------------------------------
local jobs = {}         -- pending mocked vim.system jobs (FIFO)
local written_files = {} -- path -> bytes written by mocks
local fail_tool = nil    -- when set, this tool "fails" once per invocation

local function write_file(path, bytes)
  local f = io.open(path, "wb")
  if f then
    f:write(bytes)
    f:close()
    written_files[path] = bytes
  end
end

local function tool_of(cmd)
  for _, a in ipairs(cmd) do
    if a == "xelatex" or a == "gs" or a == "convert" or a == "identify"
        or a == "rsvg-convert" or a == "typst" then
      return a
    end
  end
  return tostring(cmd[1])
end

local function in_dir(job, dir)
  for _, a in ipairs(job.cmd) do
    if type(a) == "string" and a:find(dir, 1, true) then
      return true
    end
  end
  return false
end

-- shared convert handler (reached via vim.fn.system AND vim.system).
-- Frame-aware: every decoration command starts with the card subshell whose
-- "-size WxH" is the OUTER framed canvas (icons embed a further inner
-- "-size 44x44" for their content canvas, so the FIRST match wins).
local function do_convert(argv)
  local out = argv[#argv]
  if type(out) ~= "string" or not out:match("%.png$") then
    return { code = 0, stdout = "", stderr = "" }
  end
  local w, h = 44, 44
  for i, a in ipairs(argv) do
    if a == "-size" and type(argv[i + 1]) == "string" then
      local sw, sh = argv[i + 1]:match("^(%d+)x(%d+)$")
      if sw then
        w, h = tonumber(sw), tonumber(sh)
        break -- first -size = outer framed canvas
      end
    end
  end
  write_file(out, fake_png(w, h, "c"))
  return { code = 0, stdout = "", stderr = "" }
end

local function simulate_job(job)
  local tool = tool_of(job.cmd)
  local failres = { code = 1, stdout = "", stderr = tool .. " failed (mock)" }
  if tool == "xelatex" then
    local dir = job.outdir
    if fail_tool == "xelatex" then
      write_file(dir .. "/out.log",
        "! Undefined control sequence.\nl.5 \\thisdoesnotexist\n")
      return failres
    end
    write_file(dir .. "/out.pdf", "%PDF-1.4 synthetic\n")
    return { code = 0, stdout = "", stderr = "" }
  elseif tool == "gs" then
    if job.bbox then
      return { code = 0, stdout = "", stderr =
        "%%BoundingBox: 0 0 100 50\n%%HiResBoundingBox: 0 0 100 50\n" }
    end
    if fail_tool == "gs" then
      return failres
    end
    write_file(job.outfile, fake_png(20, 10, "gs"))
    return { code = 0, stdout = "", stderr = "" }
  elseif tool == "convert" then
    return do_convert(job.cmd)
  elseif tool == "identify" then
    return { code = 0, stdout = "20 10", stderr = "" }
  elseif tool == "rsvg-convert" then
    local out = job.cmd[#job.cmd]
    write_file(out, fake_png(20, 10, "svg"))
    return { code = 0, stdout = "", stderr = "" }
  end
  return { code = 0, stdout = "", stderr = "" }
end

local function sys_mock(cmd, opts, cb)
  local job = { cmd = cmd, cb = cb, outdir = nil, outfile = nil, bbox = false }
  for _, a in ipairs(cmd) do
    if type(a) == "string" then
      local d = a:match("^%-output%-directory=(.+)$")
      if d then
        job.outdir = d
      end
      local f = a:match("^%-sOutputFile=(.+)$")
      if f then
        job.outfile = f
      end
      if a == "-sDEVICE=bbox" then
        job.bbox = true
      end
    end
  end
  jobs[#jobs + 1] = job
  return { pid = #jobs, kill = function() end, wait = function() end }
end

local function fn_system_mock(argv)
  if type(argv) == "table" and argv[1] == "convert" then
    do_convert(argv)
  end
  pcall(function()
    vim.v.shell_error = 0
  end)
  return ""
end

  -- complete pending jobs (optionally only those whose command touches dir)
local function take_job(pred)
  for i, job in ipairs(jobs) do
    if not pred or pred(job) then
      table.remove(jobs, i)
      return job
    end
  end
  return nil
end

local function run_job(job)
  local res = simulate_job(job)
  vim.schedule(function()
    job.cb(res)
  end)
  vim.wait(50) -- pump scheduled callbacks; new jobs may be spawned
end

local function drain(pred)
  for _ = 1, 500 do
    local job = take_job(pred)
    if not job then
      return
    end
    run_job(job)
  end
  fail("drain: too many jobs, pipeline stuck?")
end

-- ---------------------------------------------------------------------------
-- module (re)loading + buffer fixtures
-- ---------------------------------------------------------------------------
local M, sim
local tmpdirs = {}

local function cleanup_tmpdirs()
  for _, d in ipairs(tmpdirs) do
    pcall(vim.fn.delete, d, "rf")
  end
  tmpdirs = {}
end

local function reset_world()
  cleanup_tmpdirs()
  pcall(api.nvim_del_augroup_by_name, "MathPreview")
  jobs = {}
  written_files = {}
  fail_tool = nil
  sim = Sim.new()
  -- fresh module instance: clean internal state per test
  M = dofile(module_path)
  if M._tmpdir_path then
    tmpdirs[#tmpdirs + 1] = M._tmpdir_path
  end
  M._cell_override = { 10, 20 }
  M._emit = function(data)
    sim:feed(data)
  end
  vim.system = sys_mock
  vim.fn.system = fn_system_mock
  vim.g.mathpreview_idle_timeout = 0 -- Sigma stays; no teardown timer
  -- Lifecycle assertions use the full wrapper; engine selection is exercised
  -- by mathpreview_speed.lua and the real compiler/pty suites.
  vim.g.mathpreview_preamble_mode = "full"
  vim.g.mathpreview_engine = "tex" -- lifecycle only; web path owned by speed
end

local function setup_buffer(lines, ft)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].buftype = ""
  vim.bo[buf].filetype = ft or "tex"
  return buf
end

local MATH_LINES = {
  "intro text",
  "$$ E = mc^2 $$",      -- subject A (line 2)
  "middle text",
  "$$ F = m a $$",       -- subject B (line 4)
  "more text",
  "$$ G = h f $$",       -- subject C (line 6)
  "tail text",
}

local function cursor_at(lnum, col)
  api.nvim_win_set_cursor(0, { lnum, col or 4 })
end

-- fire the auto-preview trigger (the CursorMoved autocmd callback)
local function fire_auto()
  local acs = api.nvim_get_autocmds({ group = "MathPreview", event = "CursorMoved" })
  assert_true(#acs > 0, "MathPreview CursorMoved autocmd not found (setup()?)")
  for _, ac in ipairs(acs) do
    if ac.callback then
      ac.callback()
    end
  end
end

-- ---------------------------------------------------------------------------
-- composite assertions
-- ---------------------------------------------------------------------------
local function expect_violation_free(where)
  local v = sim:violations_str()
  if v ~= "" then
    fail(where .. ": protocol violations: " .. v .. " | state: " .. sim:dump())
  end
end

-- invariant: at most ONE preview-owned placement + external image unharmed;
-- reports every problem class found, not just the first one
local function expect_invariant(where, exactly)
  local problems = {}
  local pl = sim:module_placements()
  local max = exactly or 1
  if #pl > max then
    problems[#problems + 1] = ("%d preview-owned placements (limit %d)")
      :format(#pl, max)
  end
  if exactly then
    assert_eq(#pl, exactly, where .. ": placement count")
  end
  local ok, why = sim:external_ok()
  if not ok then
    problems[#problems + 1] = why
  end
  local v = sim:violations_str()
  if v ~= "" then
    problems[#problems + 1] = "protocol violations: " .. v
  end
  if #problems > 0 then
    fail(where .. ": " .. table.concat(problems, " | ") .. " | state: " .. sim:dump())
  end
  return pl[1]
end

-- render the subject under the cursor to completion; returns content id.
-- Assertions are collected softly so a baseline run surfaces every red in
-- the whole scenario instead of stopping at the first bogus put.
local soft_failures = {}

local function soft(fn)
  local ok, err = pcall(fn)
  if not ok then
    soft_failures[#soft_failures + 1] = tostring(err)
  end
  return ok
end

local function soft_invariant(where, exactly)
  local box = {}
  soft(function()
    box.pl = expect_invariant(where, exactly)
  end)
  return box.pl
end

local function soft_finish(where)
  if #soft_failures > 0 then
    local msgs = {}
    for i, m in ipairs(soft_failures) do
      msgs[i] = ("  [%d] %s"):format(i, (m:gsub("\n", " ")))
    end
    fail(where .. " (" .. #soft_failures .. " failed steps):\n"
      .. table.concat(msgs, "\n"))
  end
end

local function soft_render_content(where)
  local box = {}
  soft(function()
    M.preview({ silent = true })
    box.pl = expect_invariant(where .. " hourglass", 1)
    drain()
    box.pl = expect_invariant(where .. " content", 1)
    assert_true(box.pl.has_data, where .. ": content placed without data")
    assert_eq(sim.tx_count[box.pl.id], 1, where .. ": content transmitted once")
  end)
  return box.pl
end

local function render_content(where)
  local pl = soft_render_content(where)
  soft_finish(where)
  return pl and pl.id
end

-- ===========================================================================
-- tests
-- ===========================================================================
local tests = {}
local function T(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

T("content render leaves exactly one preview placement; unrelated image survives", function()
  sim:inject_external(7, fake_png(9, 9, "ext"))
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  local content_id = render_content("first render")
  local hour_id = M._icons.hour.id
  assert_true(content_id >= 67108864, "content id comes from session-unique range")
  assert_true(hour_id >= 67108864 and hour_id ~= content_id,
    "hourglass id distinct + session-unique")
  assert_eq(sim.tx_count[7], nil, "external image never retransmitted by module")
  -- transmitted payload must decode to a synthetic PNG written by the mocked
  -- pipeline (real payload check, not substring)
  local content_bytes = sim.images[content_id].data
  assert_true(content_bytes and content_bytes:sub(1, 8) == "\137PNG\r\n\26\n",
    "transmitted payload is a PNG after base64 decode")
  local found = false
  for _, bytes in pairs(written_files) do
    if bytes == content_bytes then
      found = true
    end
  end
  assert_true(found, "transmitted payload matches a pipeline output file")
end)

local function placement_at(pl)
  return string.format("%s@%s", tostring(pl.x) .. "," .. tostring(pl.y),
    pl.cell and (pl.cell.row .. ";" .. pl.cell.col) or "nocell")
end

T("cycle re-places without retransmit and keeps exactly one placement", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  local id = render_content("cycle")
  local before = expect_invariant("pre-cycle", 1)
  M.cycle()
  local after = expect_invariant("post-cycle", 1)
  assert_eq(after.id, id, "same content id after cycle")
  assert_eq(sim.tx_count[id], 1, "no retransmit on cycle")
  assert_true(placement_at(after) ~= placement_at(before), "placement moved")
end)

T("Sigma on leave; re-entering re-places cached content without retransmit", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  M.setup()
  local id = render_content("sigma")
  -- leave the subject -> Sigma
  cursor_at(1)
  fire_auto()
  local pl = expect_invariant("sigma shown", 1)
  assert_true(pl.id ~= id, "Sigma icon is not the content image")
  assert_true(sim.images[id] and sim.images[id].data ~= nil,
    "content data kept cached (lowercase delete)")
  -- re-enter the subject -> cached content, zero retransmit
  local sigma_tx = sim.tx_count[pl.id] or 0
  cursor_at(2)
  fire_auto()
  local back = expect_invariant("cached content re-placed", 1)
  assert_eq(back.id, id, "original content id restored")
  assert_eq(sim.tx_count[id], 1, "content NOT retransmitted (data was cached)")
  assert_eq(sim.tx_count[pl.id], sigma_tx, "sigma not retransmitted either")
end)

T("clear removes all owned images/data, spares external, icons retransmit after", function()
  sim:inject_external(7, fake_png(9, 9, "ext"))
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  M._gen_icons()
  local hour_id = M._icons.hour.id
  soft_render_content("clear")
  soft(function()
    M.clear()
    expect_invariant("after clear", 0)
  end)
  local content_id
  soft(function()
    for id, img in pairs(sim.images) do
      if img.source == "module" and id ~= hour_id then
        content_id = id
      end
    end
    assert_true(content_id ~= nil, "a content image existed before clear")
    assert_true(content_id == nil or sim.images[content_id].freed,
      "content data freed by clear")
    assert_true(sim.images[hour_id] == nil or sim.images[hour_id].freed,
      "hourglass data freed by clear")
  end)
  -- next preview must retransmit the icon (its data was actually deleted)
  soft(function()
    cursor_at(4)
    M.preview({ silent = true })
    assert_eq(sim.tx_count[hour_id], 2, "hourglass retransmitted after data freed")
    drain()
    expect_invariant("after re-preview", 1)
  end)
  soft_finish("clear/teardown scenario")
end)

T("clear while render callbacks pending: no resurrection, no output after clear", function()
  sim:inject_external(7, fake_png(9, 9, "ext"))
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  soft(function()
    M.preview({ silent = true })
    expect_invariant("hourglass", 1)
  end)
  local marks
  soft(function()
    M.clear()
    expect_invariant("after clear", 0)
    marks = #sim.violations
  end)
  soft(function()
    marks = marks or #sim.violations
    drain() -- complete the pending render: callbacks must be invalidated
    assert_eq(#sim.violations, marks, "no further protocol activity after clear")
    expect_invariant("no resurrection after pending callback", 0)
  end)
  soft_finish("clear-pending scenario")
end)

T("rapid different-subject previews: per-render workdirs, out-of-order completion", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  M.preview({ silent = true })
  cursor_at(4)
  M.preview({ silent = true })
  expect_invariant("second hourglass", 1)
  -- per-render workdirs: superseded compiles must not share out.pdf/out.png
  local dirs = {}
  for _, job in ipairs(jobs) do
    if job.outdir then
      dirs[job.outdir] = true
    end
  end
  local n = 0
  for _ in pairs(dirs) do
    n = n + 1
  end
  assert_eq(n, 2, "each in-flight render got its own workdir")
  local dir_b, best = nil, -1
  for d in pairs(dirs) do
    local n2 = tonumber(d:match("/r(%d+)$"))
    if n2 and n2 > best then
      best = n2
      dir_b = d
    end
  end
  assert_true(dir_b, "no workdir recorded")
  -- complete ONLY the newest render's chain (out-of-order vs the old one)
  drain(function(job)
    return in_dir(job, dir_b)
  end)
  expect_invariant("newest content wins", 1)
  -- now let the superseded render finish: must be discarded silently
  local known_tx = {}
  for id in pairs(sim.tx_count) do
    known_tx[id] = true
  end
  drain()
  local pl = expect_invariant("superseded render discarded", 1)
  -- the discarded render's content was never transmitted
  for id in pairs(sim.tx_count) do
    if not known_tx[id] and id ~= pl.id then
      fail("superseded render transmitted content id " .. id)
    end
  end
end)

T("pending same-subject CursorMoved does not respawn the compile", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  M.setup()
  fire_auto()
  assert_eq(#jobs, 1, "first trigger spawns one compile")
  for i = 1, 5 do
    fire_auto()
  end
  assert_eq(#jobs, 1, "repeated CursorMoved while pending must NOT respawn")
  drain()
  expect_invariant("content after pending compile", 1)
  local before = #jobs
  fire_auto() -- same subject, state complete: zero work
  assert_eq(#jobs, before, "no further compiles after completion")
end)

T("failed render: bug icon then error hint, exactly one placement", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  fail_tool = "xelatex"
  M.preview({ silent = true })
  expect_invariant("hourglass", 1)
  drain()
  local pl = expect_invariant("error hint placed", 1)
  assert_true(pl.id >= 67108864, "error hint uses a session-unique id")
  assert_true(pl.has_data, "hint placed with data (fresh id, retransmitted)")
  -- hourglass and bug data stay cached (lowercase deletes)
  assert_true(M._icons.hour.id ~= pl.id and sim.images[M._icons.hour.id] ~= nil,
    "hourglass image tracked")
end)

T("re-render failure frees the old content data (no orphan)", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  local id = render_content("rerender-fail")
  fail_tool = "gs"
  M.zoom_step(1.25)
  drain()
  expect_invariant("bug icon after failed re-render", 1)
  assert_true(sim.images[id] ~= nil and sim.images[id].freed,
    "old content data freed after failed re-render")
  assert_eq(M.state, nil, "state cleared after failure")
end)

T("zoom re-render uses cached pdf: new id, old freed, one placement", function()
  setup_buffer(MATH_LINES, "tex")
  cursor_at(2)
  local id = render_content("zoom")
  local pdf = M.state.pdf
  assert_true(pdf and vim.fn.filereadable(pdf) == 1, "pdf cached in state")
  local dir = M.state.dir
  M.zoom_step(1.25)
  drain()
  local pl = expect_invariant("after zoom re-render", 1)
  assert_true(pl.id ~= id, "new content id after zoom")
  assert_true(sim.images[id].freed, "old content data freed")
  assert_eq(sim.tx_count[pl.id], 1, "new content transmitted exactly once")
  assert_eq(M.state.pdf, pdf, "cached pdf path still valid across zoom")
  assert_eq(vim.fn.filereadable(pdf), 1, "cached pdf still on disk")
  assert_eq(vim.fn.isdirectory(dir), 1, "cached pdf's workdir kept")
end)

T("APC unit splitter: control sequences never split, order preserved, bounded", function()
  -- NOTE: tests the new queue's atomic-unit splitting; the original baseline
  -- chunked arbitrary 2048-byte pieces mid-APC and has no such API.
  local png = fake_png(64, 64, string.rep("A", 9000)) -- forces several chunks
  local blob = "\27[3;5H"                -- CUP (CSI, not APC)
    .. M.transmit(4242, png)             -- several APC transmit chunks
    .. "\27[9;9H"
    .. "\27_Ga=d,d=I,i=4242,q=1\27\\"
  local units = M._split_apc_units(blob)
  local concat = table.concat(units, "")
  assert_eq(concat, blob, "splitting must not lose or reorder bytes")
  local max_len = 0
  for _, u in ipairs(units) do
    local n_start = select(2, u:gsub("\27_G", ""))
    local n_end = select(2, u:gsub("\27\\", ""))
    assert_eq(n_start, n_end, "unit contains only complete APCs")
    if #u > max_len then
      max_len = #u
    end
  end
  assert_true(max_len <= 4096,
    "complete framed units stay below a 4 KiB write budget, got " .. max_len)
  assert_true(#units >= 4, "large transmit is split at APC boundaries")
end)

T("allocating preview IDs does not reseed Lua's shared RNG", function()
  math.randomseed(1976)
  local expected = { math.random(), math.random(), math.random() }
  math.randomseed(1976)
  M._gen_icons()
  for _, value in ipairs(expected) do
    assert_eq(math.random(), value, "image namespacing must not change global RNG")
  end
end)

T("full lifecycle march: content/hourglass/content/Sigma/cached/error/clear/cycle", function()
  sim:inject_external(7, fake_png(9, 9, "ext"))
  setup_buffer(MATH_LINES, "tex")
  M.setup()
  -- 1. content A
  cursor_at(2)
  local a_id
  soft(function()
    a_id = soft_render_content("march content A").id
  end)
  -- 2. new subject -> hourglass -> content B
  cursor_at(4)
  local b_id
  soft(function()
    M.preview({ silent = true })
    soft_invariant("march hourglass", 1)
    drain()
    local pl = soft_invariant("march content B", 1)
    b_id = pl and pl.id
    assert_true(b_id ~= nil, "march content B placed")
    if b_id and a_id then
      assert_true(b_id ~= a_id, "new subject gets a new image id")
      assert_true(sim.images[a_id].freed, "superseded content data freed")
    end
  end)
  -- 3. leave -> Sigma
  cursor_at(1)
  local sigma_id
  soft(function()
    fire_auto()
    local pl = soft_invariant("march Sigma", 1)
    sigma_id = pl and pl.id
    assert_true(sigma_id ~= nil, "Sigma shown")
    if b_id then
      assert_true(sim.images[b_id].data ~= nil,
        "content B data cached under Sigma")
    end
  end)
  -- 4. re-enter -> cached content
  cursor_at(4)
  soft(function()
    fire_auto()
    local pl = soft_invariant("march cached content", 1)
    assert_true(pl ~= nil, "content re-placed after re-entering")
    if pl then
      if b_id then
        assert_eq(pl.id, b_id, "cached content re-placed")
      end
      assert_eq(sim.tx_count[pl.id], 1, "no retransmit for cached content")
    end
  end)
  -- 5. failing render -> hourglass -> bug -> error hint
  cursor_at(6)
  soft(function()
    fail_tool = "xelatex"
    M.preview({ silent = true })
    drain()
    local pl = soft_invariant("march error hint", 1)
    assert_true(pl ~= nil and pl.has_data, "hint placed with data")
  end)
  -- 6. clear
  soft(function()
    M.clear()
    expect_invariant("march clear", 0)
  end)
  -- 7. preview again -> hourglass retransmitted -> content D
  cursor_at(2)
  soft(function()
    fail_tool = nil
    M.preview({ silent = true })
    local hour2 = soft_invariant("march hourglass 2", 1)
    assert_true(hour2 ~= nil and hour2.has_data,
      "hourglass retransmitted after clear freed it")
    drain()
    soft_invariant("march content D", 1)
  end)
  -- 8. cycle the placement through all four corners
  local prev
  for i = 1, 4 do
    soft(function()
      M.cycle()
      local pl = soft_invariant("march cycle " .. i, 1)
      if pl then
        if prev then
          assert_true(placement_at(pl) ~= placement_at(prev),
            "cycle moved placement " .. i)
        end
        prev = pl
      end
    end)
  end
  soft_finish("full lifecycle march")
end)

-- ===========================================================================
-- runner
-- ===========================================================================
vim.notify = function() end -- keep headless output clean

local passed, failures = 0, {}
for _, t in ipairs(tests) do
  reset_world()
  soft_failures = {}
  local ok, err = pcall(t.fn)
  if ok then
    passed = passed + 1
    print("PASS  " .. t.name)
  else
    failures[#failures + 1] = { name = t.name, err = tostring(err) }
    print("FAIL  " .. t.name)
    print("      " .. tostring(err):gsub("\n", "\n      "))
  end
end
cleanup_tmpdirs()

print(("="):rep(60))
if baseline then
  print(("Baseline: %s"):format(baseline))
end
print(("result: %d passed, %d failed (%s)")
  :format(passed, #failures, module_path))
if #failures > 0 then
  os.exit(1)
end
os.exit(0)
