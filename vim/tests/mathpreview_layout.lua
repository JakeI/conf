-- mathpreview_layout.lua -- frame + viewport geometry suite for
-- lua/mathpreview.lua.
--
-- Owns the frame/card compositing and the viewport placement:
--   * every subject (vector, PNG, SVG, PDF, icons, error hints) is shown on
--     ONE composited framed card (12px padding, 1px rounded muted border,
--     1-cell external margin by default), drawn at DISPLAY pixel size so
--     border/padding stay screen-pixel thin under raster scaling and zoom
--   * fullscreen always centers the framed canvas in the ACTIVE window's
--     buffer text viewport: asymmetric split origins, line-number/sign/fold
--     columns, winbar and statusline are respected (never editor-wide,
--     never top-left)
--   * fit budgets subtract margin + padding + border BEFORE scaling; tiny
--     windows and extreme zoom stay bounded (no NaN/negative sizes)
--
-- Uses REAL Neovim windows (headless splits/gutters) + mocked external
-- tools (no real compilers: xelatex/gs/convert/identify/rsvg-convert are
-- fake).  Viewport expectations are computed INDEPENDENTLY from raw
-- getwininfo/screenpos data, never by comparing M._window_px to itself.
--
-- Run:  nvim --headless -u NONE -i NONE -n -l tests/mathpreview_layout.lua
-- Baseline red proof (saved pre-frame revision; the suite must FAIL there
-- with vector top-left / no frame / viewport-offset findings):
--   MATHPREVIEW_BASELINE=/tmp/opencode/nvim-revision-baseline/mathpreview-protocol.lua \
--     nvim --headless -u NONE -i NONE -n -l tests/mathpreview_layout.lua
--   (the baseline path may also be passed as the first script argument)

local api = vim.api
local fn = vim.fn

-- ---------------------------------------------------------------------------
-- locate the module under test (real module or saved baseline via env/arg)
-- ---------------------------------------------------------------------------
local script = (arg and arg[0]) or "tests/mathpreview_layout.lua"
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
local function assert_near(got, want, tol, msg)
  if math.abs(got - want) > tol then
    fail(("%s: expected %s +/- %d, got %s"):format(msg or "assert_near",
      tostring(want), tol, tostring(got)))
  end
end
local function assert_isnan(v, msg)
  if v == v then
    fail(msg or "expected NaN, got " .. tostring(v))
  end
end

local M, emit = nil, {}

-- the frame/viewport revision ships hooks the saved baseline lacks; fail
-- with a clear finding instead of a confusing nil-index error
local function need(hook)
  if type(M[hook]) ~= "function" then
    fail("module under test lacks M." .. hook
      .. " (needs the frame + viewport geometry revision)")
  end
end

-- ---------------------------------------------------------------------------
-- synthetic PNG (IHDR dims readable by the module's png_dims)
-- ---------------------------------------------------------------------------
local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
    math.floor(n / 256) % 256, n % 256)
end
local function fake_png(w, h, tag)
  return "\137PNG\r\n\26\n" .. u32(13) .. "IHDR" .. u32(w) .. u32(h)
    .. "\8\6\0\0\0" .. u32(0) .. "IDAT" .. (tag or "x") .. "IEND"
end

-- ---------------------------------------------------------------------------
-- environment mocks: external tools via vim.system + vim.fn.system
-- ---------------------------------------------------------------------------
local jobs = {}          -- pending mocked vim.system jobs (FIFO)
local written_files = {} -- path -> bytes written by mocks
local fail_tool = nil    -- when set, this tool "fails"
local identify_dims = "20 10"
local gs_dims = { 20, 10 }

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

local function arg_after(cmd, flag)
  for i, a in ipairs(cmd) do
    if a == flag and type(cmd[i + 1]) == "string" then
      return cmd[i + 1]
    end
  end
  return nil
end

-- frame-aware fake convert: the card subshell comes first, so the FIRST
-- "-size WxH" is the OUTER framed canvas (icons embed a further inner
-- "-size 44x44" content canvas)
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
  local okres = { code = 0, stdout = "", stderr = "" }
  local failres = { code = 1, stdout = "", stderr = tool .. " failed (mock)" }
  if tool == "xelatex" then
    if fail_tool == "xelatex" then
      write_file(job.outdir .. "/out.log",
        "! Undefined control sequence.\nl.5 \\thisdoesnotexist\n")
      return failres
    end
    write_file(job.outdir .. "/out.pdf", "%PDF-1.4 synthetic\n")
    return okres
  elseif tool == "gs" then
    if job.bbox then
      return { code = 0, stdout = "", stderr =
        "%%BoundingBox: 0 0 100 50\n%%HiResBoundingBox: 0 0 100 50\n" }
    end
    if fail_tool == "gs" then
      return failres
    end
    write_file(job.outfile, fake_png(gs_dims[1], gs_dims[2], "gs"))
    return okres
  elseif tool == "convert" then
    return do_convert(job.cmd)
  elseif tool == "identify" then
    return { code = 0, stdout = identify_dims, stderr = "" }
  elseif tool == "rsvg-convert" then
    write_file(arg_after(job.cmd, "-o"), fake_png(20, 10, "svg"))
    return okres
  end
  return okres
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
  for _ = 1, 800 do
    local job = take_job(pred)
    if not job then
      return
    end
    run_job(job)
  end
  fail("drain: too many jobs, pipeline stuck?")
end

-- ---------------------------------------------------------------------------
-- module (re)loading + window/buffer fixtures
-- ---------------------------------------------------------------------------
local tmpdirs = {}

local function cleanup_tmpdirs()
  for _, d in ipairs(tmpdirs) do
    pcall(fn.delete, d, "rf")
  end
  tmpdirs = {}
end

local GVARS = {
  "padding", "border_width", "border_radius", "border_color", "margin",
  "cell", "zoom", "bg_alpha", "idle_timeout", "enabled", "filetypes",
  "raster_scale", "timeout", "preamble", "texdir",
}

local function reset_world()
  cleanup_tmpdirs()
  pcall(api.nvim_del_augroup_by_name, "MathPreview")
  vim.cmd("silent! only")           -- single window again
  vim.cmd("silent! wincmd |")       -- ...at full frame size (80x24)
  vim.cmd("silent! wincmd _")
  jobs = {}
  written_files = {}
  fail_tool = nil
  identify_dims = "20 10"
  gs_dims = { 20, 10 }
  api.nvim_set_hl(0, "FloatBorder", {})
  emit = {}
  M = dofile(module_path)
  if M._tmpdir_path then
    tmpdirs[#tmpdirs + 1] = M._tmpdir_path
  end
  M._cell_override = { 10, 20 } -- stable cell for real-window geometry
  M._emit = function(data)
    emit[#emit + 1] = data
  end
  vim.system = sys_mock
  vim.fn.system = fn_system_mock
  vim.notify = function() end -- keep headless output clean
  for _, name in ipairs(GVARS) do
    vim.g["mathpreview_" .. name] = nil
  end
  vim.g.mathpreview_idle_timeout = 0 -- Sigma stays; no teardown timer
  vim.g.mathpreview_preamble_mode = "full" -- geometry, not engine selection
end

-- unique scratch dir for fixture files (cleaned at suite end)
local fixdirs = {}
local function fixdir()
  local d = fn.tempname() .. "-layoutfix" .. tostring(#fixdirs + 1)
  fn.mkdir(d, "p")
  fixdirs[#fixdirs + 1] = d
  return d
end

local function setup_buffer(lines, ft)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].buftype = ""
  vim.bo[buf].filetype = ft or "tex"
  return buf
end

-- gutter options on a window: number (4 cols) + signcolumn (2) + foldcolumn
local function with_gutters(win)
  api.nvim_set_option_value("number", true, { win = win, scope = "local" })
  api.nvim_set_option_value("signcolumn", "yes", { win = win, scope = "local" })
  api.nvim_set_option_value("foldcolumn", "3", { win = win, scope = "local" })
end

local MATH_LINES = {
  "intro text",
  "$$ E = mc^2 $$",
  "middle text",
}

local function cursor_at(lnum, col)
  api.nvim_win_set_cursor(0, { lnum, col or 4 })
end

-- asymmetric split: the subject buffer in a narrow LEFT window (44 cols)
-- and again in the focused RIGHT window (30 cols).  The right window's
-- viewport origin sits past the left window's full width, so fullscreen
-- centering must respect the split origin, not the editor origin.
local function open_split(subject_lines, left_width, right_width)
  setup_buffer(subject_lines, "tex")
  with_gutters(0)
  vim.cmd("rightbelow vnew")
  setup_buffer(subject_lines, "tex")
  with_gutters(0)
  api.nvim_win_set_width(0, right_width or 30)
  api.nvim_win_set_width(fn.win_getid(fn.winnr("h")), left_width or 44)
  return fn.win_getid(), fn.win_getid(fn.winnr("h")) -- right (current), left
end

-- ---------------------------------------------------------------------------
-- INDEPENDENT viewport / geometry expectations (from raw API data only)
-- ---------------------------------------------------------------------------
-- pixel rect of a window's buffer text viewport, computed here from raw
-- getwininfo fields + cell arithmetic (deliberately NOT M._window_px)
local function viewport_px(winid, cellw, cellh)
  local info = fn.getwininfo(winid)[1]
  assert_true(info, "no getwininfo for window " .. tostring(winid))
  local x = (info.wincol - 1 + info.textoff) * cellw
  local y = (info.winrow - 1 + (info.winbar == 1 and 1 or 0)) * cellh
  local w = (info.width - info.textoff) * cellw
  local h = info.height * cellh
  return x, y, w, h
end

-- content budget: viewport minus 2*(1-cell margin + 12px pad + 1px border)
local function content_budget(vw, vh, cellw, cellh)
  return vw - 2 * (cellw * 1 + 12 + 1), vh - 2 * (cellh * 1 + 12 + 1)
end

-- raster display size for a w×h source in full mode (independent recompute)
local function raster_full_size(w, h, vw, vh, cellw, cellh)
  local availw, availh = content_budget(vw, vh, cellw, cellh)
  local scale = math.min(availw / w, availh / h)
  local dw = math.min(availw, math.max(1, math.floor(w * scale + 0.5)))
  local dh = math.min(availh, math.max(1, math.floor(h * scale + 0.5)))
  return dw, dh
end

-- parse the LAST placement (a=p) from the captured terminal output; the
-- CUP directly before the APC determines the cell, X/Y are in-cell offsets
local function last_placement()
  local bytes = table.concat(emit)
  local pos, found = 1, nil
  while true do
    local s = bytes:find("\27_Ga=p,", pos, true)
    if not s then
      break
    end
    local e = bytes:find("\27\\", s, true)
    assert_true(e, "unterminated placement APC")
    local params = bytes:sub(s + 3, e - 1)
    local r, c = bytes:sub(1, s - 1):match("\27%[(%d+);(%d+)H%s*$")
    local X = tonumber(params:match("X=(%-?%d+)"))
    local Y = tonumber(params:match("Y=(%-?%d+)"))
    if r and X and Y then
      found = {
        row = tonumber(r), col = tonumber(c), X = X, Y = Y,
        id = tonumber(params:match("i=(%d+)")),
      }
    end
    pos = e + 2
  end
  return found
end

-- pixel position of the last placement (cell + in-cell offset = exact px)
local function placement_px(cellw, cellh)
  local pl = last_placement()
  assert_true(pl, "no placement emitted")
  return (pl.col - 1) * cellw + pl.X, (pl.row - 1) * cellh + pl.Y, pl
end

-- assert the last placement centers a ow×oh canvas in the CURRENT window's
-- text viewport (independent expectation) within tol px, and is NOT at the
-- viewport's top-left margin (the saved baseline puts fullscreen there)
local function assert_full_centered(where, ow, oh, tol)
  tol = tol or 1
  local cw, chh = unpack(M.cell_size())
  local x, y = placement_px(cw, chh)
  local wid = fn.win_getid()
  local vx, vy, vw, vh = viewport_px(wid, cw, chh)
  local ex = vx + math.max(0, math.floor((vw - ow) / 2))
  local ey = vy + math.max(0, math.floor((vh - oh) / 2))
  assert_near(x, ex, tol, where .. ": horizontal centering")
  assert_near(y, ey, tol, where .. ": vertical centering")
  assert_true(x > vx and y > vy,
    where .. ": fullscreen must be centered, not at the viewport top-left")
  return x, y
end

-- ===========================================================================
-- tests
-- ===========================================================================
local tests = {}
local function T(name, fn_)
  tests[#tests + 1] = { name = name, fn = fn_ }
end

-- 1. pure viewport helper: gutters, winbar, statusline semantics
T("viewport helper: textoff, winbar row, statusline/height semantics", function()
  need("_win_viewport_px")
  -- synthetic getwininfo: asymmetric split at screen row 3, col 11, with
  -- 6 gutter columns and a winbar row above the buffer
  local x, y, w, h = M._win_viewport_px(3, 11, 40, 10, 6, 1, 10, 20)
  assert_eq(x, (11 - 1 + 6) * 10, "x skips gutter columns + split origin")
  assert_eq(y, (3 - 1 + 1) * 20, "y skips winbar row (winbar=1)")
  assert_eq(w, (40 - 6) * 10, "width excludes gutter columns")
  assert_eq(h, 10 * 20, "height excludes statusline (win height only)")
  -- without a winbar the buffer starts at the window origin row
  local _, y0 = M._win_viewport_px(3, 11, 40, 10, 6, 0, 10, 20)
  assert_eq(y0, (3 - 1) * 20, "no winbar: buffer starts at window row")
  -- zero/nil textoff (floating windows, defaults) and degenerate sizes
  local fx, fy, fw, fh = M._win_viewport_px(4, 12, 20, 5, nil, 0, 10, 20)
  assert_eq(fx, 110, "float: no gutters")
  assert_eq(fy, 60, "float: no winbar")
  assert_eq(fw, 200, "float width")
  assert_eq(fh, 100, "float height")
  local _, _, w2, h2 = M._win_viewport_px(1, 1, 0, 0, 9, 0, 10, 20)
  assert_true(w2 > 0 and h2 > 0, "degenerate window: bounded positive size")
end)

-- 2. pure geometry formulas: centering, content budget, frame outer, radius
T("geometry formulas: centering, content budget, frame outer, radius cap", function()
  need("_center_in")
  need("_content_avail")
  need("_frame_outer")
  need("_frame_radius")
  need("_fit_scale")
  -- asymmetric centering (not just floor(vw/2))
  local x, y = M._center_in(100, 200, 100, 80, 30, 20)
  assert_eq(x, 135, "x centered with asymmetric viewport origin")
  assert_eq(y, 230, "y centered")
  -- oversized image clamps at the viewport origin (no negative offset)
  x, y = M._center_in(100, 200, 40, 30, 90, 70)
  assert_eq(x, 100, "oversized: clamped at origin")
  assert_eq(y, 200, "oversized: clamped at origin")
  -- content budget subtracts margin cells + padding + border on both sides
  local aw, ah = M._content_avail(710, 440, 10, 20)
  assert_eq(aw, 710 - 2 * (10 + 12 + 1), "horizontal content budget")
  assert_eq(ah, 440 - 2 * (20 + 12 + 1), "vertical content budget")
  -- tiny viewport: bounded positive, never negative/NaN
  aw, ah = M._content_avail(10, 1, 10, 20)
  assert_true(aw >= 1 and ah >= 1, "tiny viewport: positive budget")
  assert_true(aw == aw and ah == ah, "tiny viewport: no NaN")
  -- frame outer = content + 2*(padding + border_width)
  local ow, oh = M._frame_outer(20, 10)
  assert_eq(ow, 46, "outer width 20 + 2*13")
  assert_eq(oh, 36, "outer height 10 + 2*13")
  -- radius capped at half the frame size
  assert_eq(M._frame_radius(46, 36), 8, "default radius 8")
  assert_eq(M._frame_radius(10, 8), 4, "radius capped at half the frame")
  -- fit scale: min of the two ratios, positive
  local s = M._fit_scale(100, 50, 20 / 12, 664, 394)
  assert_near(s, math.min(664 / (100 * 20 / 12), 394 / (50 * 20 / 12)), 1e-9,
    "fit scale = min ratio")
  assert_true(s > 0, "fit scale positive")
end)

-- 3. card + decoration argv: defaults, border off, color fallback, structure
T("card argv: defaults, border off, color fallback, decorate structure", function()
  need("_card_argv")
  need("_decorate_argv")
  -- defaults: 12px padding, 1px border, radius 8, muted color
  local a = M._card_argv(46, 36)
  assert_eq(a[2], "46x36", "card canvas size")
  assert_eq(a[3], "xc:none", "transparent base for the semi-opaque body")
  assert_eq(a[5], "rgba(255,255,255,0.9)", "body keeps default bg alpha 0.9")
  assert_eq(M._bg_alpha(), 0.9, "default body alpha: very slightly transparent")
  local joined = table.concat(a, "\0")
  assert_true(joined:find("#7f8c9f", 1, true), "muted default border color")
  assert_true(joined:find("strokewidth\0" .. "1", 1, true), "1px border")
  assert_true(joined:find("roundrectangle 0.5,0.5 44.5,34.5 8,8", 1, true),
    "border path inset by half the stroke width, radius 8")
  -- border off: no stroke, path at the canvas edge
  vim.g.mathpreview_border_width = 0
  a = M._card_argv(46, 36)
  joined = table.concat(a, "\0")
  assert_true(not joined:find("-stroke", 1, true), "border off: no stroke")
  assert_true(joined:find("roundrectangle 0,0 45,35 8,8", 1, true),
    "border off: full-canvas body path")
  vim.g.mathpreview_border_width = nil
  -- custom hex color; invalid color falls back to the muted default
  vim.g.mathpreview_border_color = "#FF8800"
  assert_eq(M._frame_color(), "#ff8800", "hex color accepted")
  vim.g.mathpreview_border_color = "#f80"
  assert_eq(M._frame_color(), "#ff8800", "#rgb expanded")
  vim.g.mathpreview_border_color = "red"
  assert_eq(M._frame_color(), "#7f8c9f", "invalid color -> muted fallback")
  vim.g.mathpreview_border_color = nil
  -- decoration argv: card subshell, content subshell, centered composite
  local argv = M._decorate_argv({ "(", "/x/content.png", ")" }, 20, 10,
    "/x/out.png")
  assert_eq(argv[1], "convert", "argv runs convert")
  assert_eq(argv[4], "46x36", "outer canvas size in argv")
  local s = table.concat(argv, "\0")
  assert_true(s:find("/x/content.png", 1, true), "content file in a subshell")
  assert_true(s:find("-gravity\0center", 1, true), "content centered")
  assert_true(s:find("-compose\0over", 1, true), "over composite")
  assert_true(s:find("-compose\0DstIn", 1, true), "content clipped to rounded mask")
  assert_eq(argv[#argv], "/x/out.png", "output path last")
  -- radius is capped inside the argv for tiny frames (20x10 -> half = 5)
  vim.g.mathpreview_border_radius = 999
  a = M._card_argv(20, 10)
  assert_eq(a[#a]:match("(%g+)$"), "5,5", "radius capped at half of 20x10")
  vim.g.mathpreview_border_radius = nil
  api.nvim_set_hl(0, "FloatBorder", { fg = 0x65758b })
  assert_eq(M._frame_color(), "#65758b", "default border follows FloatBorder")
  api.nvim_set_hl(0, "FloatBorder", {})
end)

-- 4. g overrides incl. clamps and g:mathpreview_cell (bypasses query+cache)
T("g overrides: padding/border/radius/margin clamps + mathpreview_cell", function()
  need("_frame_style")
  need("_margin_cells")
  -- padding clamps: default 12, floor 0, cap 200, junk -> default
  assert_eq(M._frame_style(), 12, "default padding/border")
  vim.g.mathpreview_padding = 0
  assert_eq(select(1, M._frame_style()), 0, "padding 0 allowed")
  vim.g.mathpreview_padding = -5
  assert_eq(select(1, M._frame_style()), 0, "negative padding clamped to 0")
  vim.g.mathpreview_padding = 9999
  assert_eq(select(1, M._frame_style()), 200, "padding clamped to 200")
  vim.g.mathpreview_padding = "junk"
  assert_eq(select(1, M._frame_style()), 12, "junk padding -> default")
  vim.g.mathpreview_padding = nil
  -- border width clamps 0..40
  vim.g.mathpreview_border_width = -3
  assert_eq(select(2, M._frame_style()), 0, "negative border clamped to 0")
  vim.g.mathpreview_border_width = 999
  assert_eq(select(2, M._frame_style()), 40, "border clamped to 40")
  vim.g.mathpreview_border_width = nil
  -- margin clamps 0..50
  assert_eq(M._margin_cells(), 1, "default margin 1 cell")
  vim.g.mathpreview_margin = 0
  assert_eq(M._margin_cells(), 0, "margin 0 allowed")
  vim.g.mathpreview_margin = -1
  assert_eq(M._margin_cells(), 0, "negative margin clamped")
  vim.g.mathpreview_margin = 77
  assert_eq(M._margin_cells(), 50, "margin clamped to 50")
  vim.g.mathpreview_margin = nil
  -- margin drives the content budget and the corner placement offsets
  local aw2 = select(1, M._content_avail(710, 440, 10, 20))
  vim.g.mathpreview_margin = 3
  local aw3 = select(1, M._content_avail(710, 440, 10, 20))
  assert_eq(aw3, aw2 - 2 * 2 * 10, "margin 3 cells widens the budget gap")
  local win = { x = 0, y = 0, w = 1000, h = 1000 }
  local x1, y1 = M._corner_pos(0, 10, 10, win, 10, 20) -- margin 3
  vim.g.mathpreview_margin = nil
  local x3, y3 = M._corner_pos(0, 10, 10, win, 10, 20) -- margin 1
  assert_eq(x3 - x1, 2 * 10, "corner x offset tracks margin cells")
  assert_eq(y1 - y3, 2 * 20, "corner y offset tracks margin cells")
  -- g:mathpreview_cell must bypass the cached query result AND the query
  M._cell_override = nil
  local queries = 0
  M._query_cell = function()
    queries = queries + 1
    return { 12, 26 }
  end
  vim.g.mathpreview_cell = { 14, 28 }
  assert_eq(M.cell_size()[1], 14, "cell override table width")
  assert_eq(M.cell_size()[2], 28, "cell override table height")
  vim.g.mathpreview_cell = "11x22"
  assert_eq(M.cell_size()[1], 11, "cell override string width")
  assert_eq(M.cell_size()[2], 22, "cell override string height")
  assert_eq(queries, 0, "cell override bypasses the query entirely")
  -- clamped to 1..512
  vim.g.mathpreview_cell = { 4000, 3000 }
  local c = M.cell_size()
  assert_eq(c[1], 512, "cell width clamped")
  assert_eq(c[2], 512, "cell height clamped")
  -- invalid override falls back to the query (no crash, warned once)
  vim.g.mathpreview_cell = "bogus"
  c = M.cell_size()
  assert_eq(c[1], 12, "invalid cell override falls back to query")
  assert_eq(queries, 1, "query ran exactly once (cached afterwards)")
  vim.g.mathpreview_cell = nil
  c = M.cell_size()
  assert_eq(c[1], 12, "cache still used after the override is gone")
  assert_eq(queries, 1, "no second query")
end)

T("native cell metadata: field order, invalid values, override and cache priority", function()
  need("_cell_from_winsize")
  local convert = M._cell_from_winsize
  assert_eq(vim.inspect(convert(40, 140, 1680, 920)), "{ 12, 23 }",
    "winsize fields are rows, cols, pixel WIDTH, pixel HEIGHT")
  assert_true(convert(40, 140, 0, 0) == nil, "no pixel metadata")
  assert_true(convert(0, 140, 1680, 920) == nil, "no rows")
  assert_true(convert(40, 0, 1680, 920) == nil, "no cols")
  assert_true(convert(40, 140, 1000000, 920) == nil, "implausible cell size")
  M._cell_override = nil
  local native_calls, queries = 0, 0
  M._native_cell = function()
    native_calls = native_calls + 1
    return { 12, 23 }
  end
  M._query_cell = function() queries = queries + 1; error("unnecessary CSI query") end
  vim.g.mathpreview_cell = { 14, 28 }
  assert_eq(M.cell_size()[1], 14, "public override precedes native")
  assert_eq(native_calls, 0, "override avoids ioctl")
  vim.g.mathpreview_cell = nil
  assert_eq(M.cell_size()[2], 23, "native cell used")
  assert_eq(M.cell_size()[1], 12, "native result cached")
  assert_eq(native_calls, 1, "native queried once")
  assert_eq(queries, 0, "native result avoids CSI")
end)

-- 5. real windows: gutter-aware viewport in asymmetric splits
T("real windows: asymmetric split origins, gutters, explicit window id", function()
  need("_window_px")
  local right, left = open_split(MATH_LINES)
  local cw, chh = unpack(M.cell_size())
  -- right window (current): origin = left window's full width + own gutters
  local x, y, w, h = M._window_px(0)
  local ex, ey, ew, eh = viewport_px(right, cw, chh)
  assert_near(x, ex, 1, "right split viewport origin (independent)")
  assert_near(y, ey, 1, "same top row in a vsplit")
  assert_near(w, ew, 1, "viewport width excludes gutters")
  assert_near(h, eh, 1, "viewport height is the window height")
  -- explicit window id: the LEFT window queried by id, not by focus
  local lx, _, lw = M._window_px(left)
  local lex, _, lew = viewport_px(left, cw, chh)
  assert_near(lx, lex, 1, "left window origin via explicit win id")
  assert_near(lw, lew, 1, "left window width via explicit win id")
  -- horizontal split below: y moves down by the upper window's full height
  vim.cmd("rightbelow split")
  setup_buffer(MATH_LINES, "tex")
  with_gutters(0)
  local below = fn.win_getid()
  local _, by = M._window_px(below)
  local _, bey = viewport_px(below, cw, chh)
  assert_near(by, bey, 1, "lower split origin (independent)")
  assert_true(by > ey, "lower window strictly below the upper one")
  -- the viewport is NOT the full window width when gutters are present
  local info = fn.getwininfo(right)[1]
  assert_true(info.textoff >= 9, "gutters present (number+sign+fold)")
  assert_true(w < info.width * cw, "viewport narrower than the window")
  -- and NOT the editor origin: the split origin shifts the viewport right
  assert_true(x > (info.textoff) * cw, "viewport origin includes the split origin")
end)

T("real winbar viewport origin agrees with first buffer character", function()
  setup_buffer({ "first buffer character" }, "tex")
  with_gutters(0)
  cursor_at(1, 0)
  local old = vim.wo.winbar
  vim.wo.winbar = " Preview geometry "
  vim.cmd("redraw")
  local sp = fn.screenpos(fn.win_getid(), 1, 1)
  local x, y = M._window_px()
  local cw, ch = unpack(M.cell_size())
  vim.wo.winbar = old
  assert_true(sp.row > 0 and sp.col > 0, "first buffer cell must be on screen")
  assert_eq(x, (sp.col - 1) * cw, "viewport starts after actual rendered gutters")
  assert_eq(y, (sp.row - 1) * ch, "viewport starts below the actual winbar")
end)

-- e2e helper: full preview of the subject under the cursor, drained
local function render_full(where)
  M.preview({ silent = true, mode = "full" })
  drain()
  assert_true(M.state, where .. ": render completed into state")
  assert_true(M.state.dw and M.state.dh and M.state.dw >= 1 and M.state.dh >= 1,
    where .. ": complete canvas dims")
  return M.state
end

-- 6. vector fullscreen centered within 1px
T("vector fullscreen: framed canvas centered in the viewport within 1px", function()
  open_split(MATH_LINES)
  cursor_at(2)
  local st = render_full("vector")
  -- fullscreen must be centered in the active viewport, never top-left
  assert_full_centered("vector", 46, 36, 1)
  -- mocked gs content is 20x10 -> framed outer 46x36 (defaults)
  assert_eq(st.dw, 46, "complete framed canvas width (20 + 2*13)")
  assert_eq(st.dh, 36, "complete framed canvas height (10 + 2*13)")
end)

-- 7. PNG fullscreen centered within 1px, aspect preserved
T("PNG fullscreen: framed canvas centered within 1px, aspect preserved", function()
  local d = fixdir()
  write_file(d .. "/pic.png", fake_png(100, 40, "pic"))
  open_split({ "see " .. d .. "/pic.png end" })
  api.nvim_win_set_cursor(0, { 1, 5 })
  local st = render_full("png")
  local cw, chh = unpack(M.cell_size())
  local _, _, vw, vh = viewport_px(fn.win_getid(), cw, chh)
  local dw, dh = raster_full_size(100, 40, vw, vh, cw, chh)
  assert_eq(st.dw, dw + 26, "framed canvas width (content + 2*13)")
  assert_eq(st.dh, dh + 26, "framed canvas height (content + 2*13)")
  assert_true(math.abs(dw / dh - 2.5) < 0.1, "aspect ratio preserved")
  assert_full_centered("png", dw + 26, dh + 26, 1)
end)

-- 8. SVG fullscreen centered within 1px
T("SVG fullscreen: framed canvas centered within 1px", function()
  local d = fixdir()
  write_file(d .. "/pic.svg", "<svg xmlns='http://www.w3.org/2000/svg'/>")
  identify_dims = "80 40"
  open_split({ "see " .. d .. "/pic.svg end" })
  api.nvim_win_set_cursor(0, { 1, 5 })
  local st = render_full("svg")
  -- mocked rsvg-convert renders a 20x10 png -> framed outer 46x36
  assert_eq(st.dw, 46, "framed canvas width")
  assert_eq(st.dh, 36, "framed canvas height")
  assert_full_centered("svg", 46, 36, 1)
end)

-- 9. PDF file fullscreen centered within 1px
T("PDF fullscreen: framed canvas centered within 1px", function()
  local d = fixdir()
  write_file(d .. "/doc.pdf", "%PDF-1.4 synthetic\n")
  open_split({ "see " .. d .. "/doc.pdf end" })
  api.nvim_win_set_cursor(0, { 1, 5 })
  local st = render_full("pdf")
  assert_full_centered("pdf", 46, 36, 1)
  assert_eq(st.dw, 46, "framed canvas width")
  assert_eq(st.dh, 36, "framed canvas height")
end)

-- 10. icons + error hint share the same default frame
T("icons and error hints get the same default frame", function()
  open_split(MATH_LINES)
  cursor_at(2)
  M._gen_icons()
  assert_true(M._icons.hour and M._icons.bug and M._icons.sigma,
    "icons generated at setup")
  -- 44x44 icon canvas + 2*(12px padding + 1px border) = 70x70
  assert_eq(M._icons.hour.w, 70, "hourglass framed at display size")
  assert_eq(M._icons.hour.h, 70, "hourglass framed at display size")
  assert_eq(M._icons.bug.w, 70, "bug icon framed")
  assert_eq(M._icons.sigma.w, 70, "sigma icon framed")
  -- failed render: bug icon + framed error hint, centered in full mode
  fail_tool = "xelatex"
  M.preview({ silent = true, mode = "full" })
  drain()
  local st = M.state
  if st then
    assert_full_centered("bug icon", st.dw, st.dh, 1)
  end
  -- the hint replaces the bug: framed 44x44 label + 26 = 70x70, centered
  local cw, chh = unpack(M.cell_size())
  local x, y, pl = placement_px(cw, chh)
  assert_near(x, (function()
    local vx, _, vw = viewport_px(fn.win_getid(), cw, chh)
    return vx + math.max(0, math.floor((vw - 70) / 2))
  end)(), 1, "error hint horizontally centered")
  assert_near(y, (function()
    local _, vy, _, vh = viewport_px(fn.win_getid(), cw, chh)
    return vy + math.max(0, math.floor((vh - 70) / 2))
  end)(), 1, "error hint vertically centered")
  assert_true(pl.id ~= M._icons.bug.id, "hint is not the bug icon")
  -- border color override reaches the card argv (frame is configurable)
  vim.g.mathpreview_border_color = "#112233"
  local a = M._card_argv(70, 70)
  assert_true(table.concat(a, "\0"):find("#112233", 1, true),
    "custom border color in the card")
  vim.g.mathpreview_border_color = nil
end)

-- 11. tiny windows: bounded sizes, no NaN/negative, placement inside viewport
T("tiny window: bounded, no NaN/negative, placement stays inside", function()
  setup_buffer(MATH_LINES, "tex")
  with_gutters(0)
  api.nvim_win_set_width(0, 4)
  api.nvim_win_set_height(0, 3)
  cursor_at(2)
  local st = render_full("tiny")
  local cw, chh = unpack(M.cell_size())
  local vx, vy, vw, vh = viewport_px(fn.win_getid(), cw, chh)
  assert_true(st.dw == st.dw and st.dh == st.dh, "canvas dims: no NaN")
  assert_true(st.dw >= 1 and st.dh >= 1, "canvas dims positive")
  local x, y = placement_px(cw, chh)
  assert_true(x == x and y == y, "placement: no NaN")
  assert_true(x >= vx and x < vx + math.max(1, vw), "x inside the viewport")
  assert_true(y >= vy and y < vy + math.max(1, vh), "y inside the viewport")
  -- corner mode on a tiny window: still bounded, no crash
  M.clear()
  emit = {}
  M._zoom = 8
  M.preview({ silent = true, mode = "corner" })
  drain()
  x, y = placement_px(cw, chh)
  assert_true(x == x and y == y, "corner placement: no NaN")
  assert_true(x >= vx and x < vx + math.max(1, vw), "corner x inside viewport")
  assert_true(y >= vy and y < vy + math.max(1, vh), "corner y inside viewport")
end)

-- 12. extreme zoom: corner mode clamps to the viewport, aspect preserved
T("extreme zoom: clamped to the content budget, aspect preserved", function()
  local d = fixdir()
  write_file(d .. "/big.png", fake_png(100, 40, "big"))
  setup_buffer({ "see " .. d .. "/big.png end" }, "tex")
  with_gutters(0)
  api.nvim_win_set_cursor(0, { 1, 5 })
  local cw, chh = unpack(M.cell_size())
  local _, _, vw, vh = viewport_px(fn.win_getid(), cw, chh)
  -- zoom 8 (raster_scale 5 * zoom 8 = 40x): clamped to the content budget
  M._zoom = 8
  M.preview({ silent = true, mode = "corner" })
  drain()
  assert_true(M.state, "zoom 8 render completed")
  local aw, ah = content_budget(vw, vh, cw, chh)
  assert_true(M.state.dw <= aw + 26 and M.state.dh <= ah + 26,
    "framed canvas fits the viewport (zoom 8)")
  local scale = math.min(aw / 100, ah / 40)
  assert_near(M.state.dw, math.floor(100 * scale + 0.5) + 26, 2,
    "zoom 8 keeps aspect (width)")
  assert_near(M.state.dh, math.floor(40 * scale + 0.5) + 26, 2,
    "zoom 8 keeps aspect (height)")
  -- zoom 0.5: raster_scale 5 * 0.5 = 2.5 -> 250x100 content
  M.clear()
  emit = {}
  M._zoom = 0.5
  M.preview({ silent = true, mode = "corner" })
  drain()
  assert_true(M.state, "zoom 0.5 render completed")
  assert_near(M.state.dw, 250 + 26, 2, "zoom 0.5 content width 250")
  assert_near(M.state.dh, 100 + 26, 2, "zoom 0.5 content height 100")
  local x, y = placement_px(cw, chh)
  assert_true(x == x and y == y, "placement: no NaN")
  -- user zoom respects the frame: zooming never scales the 1px border
  if type(M._frame_outer) == "function" then
    local ow = M._frame_outer(1, 1)
    assert_eq(ow - 1, 2 * (12 + 1), "border+padding in px")
  end
end)

T("oversized vector corner fits the same framed content budget", function()
  setup_buffer(MATH_LINES, "tex")
  with_gutters(0)
  cursor_at(2, 5)
  gs_dims = { 3000, 1800 }
  local cw, ch = unpack(M.cell_size())
  local vx, vy, vw, vh = viewport_px(fn.win_getid(), cw, ch)
  local aw, ah = content_budget(vw, vh, cw, ch)
  M.preview({ silent = true, mode = "corner" })
  drain()
  assert_true(M.state, "oversized vector render completed")
  local scale = math.min(1, aw / 3000, ah / 1800)
  assert_eq(M.state.dw, math.floor(3000 * scale) + 26, "fitted vector width")
  assert_eq(M.state.dh, math.floor(1800 * scale) + 26, "fitted vector height")
  local x, y = placement_px(cw, ch)
  assert_true(x >= vx + cw and x + M.state.dw <= vx + vw - cw,
    "vector stays within horizontal external margins")
  assert_true(y >= vy + ch and y + M.state.dh <= vy + vh - ch,
    "vector stays within vertical external margins")
end)

-- ===========================================================================
-- runner
-- ===========================================================================
local passed, failures = 0, {}
for _, t in ipairs(tests) do
  reset_world()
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
for _, d in ipairs(fixdirs) do
  pcall(fn.delete, d, "rf")
end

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
