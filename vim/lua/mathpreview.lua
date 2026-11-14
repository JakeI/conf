-- mathpreview.lua – math / image preview via the kitty graphics protocol.
--
-- Replaces the old standalone/ LaTeX preview (CursorHold → xelatex →
-- zathura): everything now renders transparently *inside* the terminal
-- next to the text, no window popping up.
--
-- What it previews (in this order):
--   1. a file path under the cursor: png/jpg/gif/webp/bmp (scaled), svg,
--      pdf (first page) and csv/tsv (rendered as a LaTeX table)
--   2. math under the cursor, depending on filetype:
--      - tex/latex/markdown/pandoc/...: \begin{env}...\end{env} (equation,
--        align, tikzpicture, ...), $$...$$ blocks, $...$, \(...\), \[...\]
--      - typst: $...$ math
--      - python/julia: the current line converted to LaTeX
--        (c**2 / c^2 → c^2, sqrt(x) → \sqrt{x}, alpha → \alpha, ...)
--
-- Pipeline: LaTeX/Typst/CSV → pdf → ghostscript bbox (natural size) →
-- gs -sDEVICE=pngalpha at a density chosen so the content PNG has exactly
-- the display pixel size (crisp, no rescaling) → ONE ImageMagick pass
-- composites the content centered over a rounded card: semi-white body
-- (default 90% opaque white, very slightly transparent), thin muted border,
-- antialiased rounded corners → kitty graphics protocol (chunked base64).
-- Every subject gets
-- the same card (real content, hourglass/Σ/bug icons, error hints); the
-- card is always drawn at display pixel size, so border/padding stay
-- screen-pixel thin under raster scaling and zoom.  Placements are put at
-- the cursor or in one of the four window corners; :MathPreviewFull
-- renders near-fullscreen, centered in the ACTIVE window's buffer text
-- viewport (line-number/sign/fold columns, winbar, split origin and
-- statusline respected).
--
-- Fast web path for plain LaTeX subjects (g:mathpreview_engine, default
-- "auto"): node + MathJax (physics package included, so \qty & friends work)
-- renders the TeX to a standalone SVG in ~0.4 s — several times faster than
-- the ~1.0-3.0 s pdfLaTeX/XeLaTeX compiles — and rsvg-convert rasterizes it
-- before the same card composite.  MathJax is an approximation: no
-- \usepackage, no tikz, no personal macros, so "auto" falls back ONCE to the
-- real TeX pipeline whenever the web render fails loudly (missing node or
-- mathjax-full, parse error, unknown environment).  "web" forces the web
-- path (bug icon on failure), "tex" always compiles like before.  The LaTeX
-- preamble settings do not apply to the web path; zoom re-renders only
-- re-rasterize the cached SVG (never re-run node).
--
-- Latency: the compiled pdf is cached in M.state, so zoom changes re-run
-- only ghostscript (+ the backdrop composite) — no LaTeX recompile.  While
-- a render runs, a small hourglass icon (pre-rendered with ImageMagick at
-- setup, no LaTeX involved) is shown at the position the real image will
-- take; a failed render replaces it with a bug icon and, if the LaTeX log
-- yields an error line, a short "LaTeX: ..." hint image (label:, no LaTeX).
--
-- Triggers: the auto preview fires on CursorHold AND immediately on
-- CursorMoved / WinEnter, so entering a window with the cursor already
-- inside a math block previews at once.  Moving WITHIN the same subject in
-- the same window does nothing at all (no recompile, not even a re-place).
-- Leaving a subject swaps the displayed image for a pre-generated dimmed Σ
-- (idle) icon; if no new subject is previewed within
-- g:mathpreview_idle_timeout seconds the image is removed entirely.
--
-- Exactly one preview-owned image placement is ever visible: every
-- transition goes through one shared replacement routine that removes the
-- previous preview placement and places the new image (same image id +
-- explicit placement id => flicker-free replace) inside a single atomic
-- write.  All image ids are allocated from a session-unique random range,
-- so deletes never touch images owned by other terminal applications, and
-- cached icon data is only retransmitted after it was actually freed.
--
-- The user's tex dir (~/conf/tex) is put on TEXINPUTS so \usepackage{greek}
-- picks up the personal greek.sty, and the combining-character filter from
-- ~/conf/tex/replace-combining.sh is inlined below.
--
-- Commands:
--   :MathPreview        render math/image under the cursor (corner placement)
--   :MathPreviewFull    render near-fullscreen (fits the window)
--   :MathPreviewCycle   cycle the placement through the four corners
--   :MathPreviewClear   remove the image from the terminal
--   :MathPreviewToggle  enable/disable the auto preview (CursorHold +
--                       CursorMoved/WinEnter triggers)
--   :MathPreviewZoom n  set the zoom (clamped to 0.5 .. 8)
--   :MathPreviewReset   remove the image and reset the corner to the default
--
-- Mappings (see setup()): <leader>y group ("Math preview"):
--   <leader>yp preview   <leader>yf fullscreen   <leader>yc cycle
--   <leader>yC clear     <leader>yt toggle auto
--   <leader>y+ zoom in   <leader>y- zoom out    (x1.25 steps, 0.5 .. 8)
--
-- Variables:
--   vim.g.mathpreview_enabled   false = CursorHold auto preview off
--                               (default: on).  Manual commands always work.
--   vim.g.mathpreview_filetypes filetypes for the auto preview
--                               (default tex/latex/markdown/pandoc/typst/
--                               python/julia)
--   vim.g.mathpreview_preamble  extra LaTeX preamble lines for the wrapper
--                               document (multi-line string).  When set, the
--                               auto profile keeps the FULL XeLaTeX wrapper
--                               (user packages are never silently replaced)
--   vim.g.mathpreview_preamble_mode  LaTeX wrapper profile:
--                               'auto' (default) compiles conservative
--                               known-safe ASCII content (standard macros/
--                               environments only, allowlist-probed) with a
--                               light amsmath+amssymb wrapper under pdfLaTeX
--                               (~0.9 s vs ~2.6 s full XeLaTeX) and falls
--                               back ONCE to the full XeLaTeX wrapper when a
--                               compile failure could plausibly be fixed by
--                               it (missing macro/package; plain syntax
--                               errors are not retried).  Unicode, custom
--                               macros, tikz, custom preamble and tables
--                               with non-ASCII cells keep the full wrapper.
--                               'full' always uses the original full XeLaTeX
--                               wrapper.  'minimal' explicitly uses the
--                               light wrapper (no automatic upgrade:
--                               greek.sty macros/Unicode are NOT guaranteed
--                               to compile there).  Invalid values warn once
--                               and behave as 'auto'.
--   vim.g.mathpreview_cache_size  how many compiled PDFs (and web SVGs) are
--                               kept for session reuse (default 8, 0
--                               disables).  Reuse is keyed by the compile
--                               identity (subject + profile/engine/preamble
--                               settings, never zoom/frame/mode) and
--                               re-validated against the -recorder out.fls
--                               INPUT file stats, so editing
--                               greek.sty/tikz.tex in place invalidates
--                               while unrelated texdir changes do not.
--                               M._clear_compile_cache() drops it explicitly
--                               (benchmarks/profilers should also set
--                               cache_size = 0 to measure true first
--                               renders).  Resolved engine executables are
--                               memoized per session (exepath is slow on
--                               large texlive bin dirs);
--                               M._clear_engine_cache() re-resolves them;
--                               M._clear_web_cache() drops web SVGs.
--   vim.g.mathpreview_engine   renderer for plain LaTeX subjects (tables and
--                               tikz always compile): 'auto' (default) tries
--                               the fast node+MathJax web path first (after
--                               an existing tex-cache hit) and falls back
--                               ONCE to the real TeX pipeline on loud web
--                               failures; 'web' always web (failure → bug
--                               icon); 'tex' always the real TeX pipeline.
--                               The web path ignores the LaTeX preamble
--                               settings (MathJax is an approximation).
--   vim.g.mathpreview_texdir    tex dir on TEXINPUTS (default "~/conf/tex")
--   vim.g.mathpreview_zoom      display size multiplier for LaTeX renders
--                               (default 2; the natural 12pt math height is
--                               drawn zoom*one cell tall)
--   vim.g.mathpreview_bg_alpha  opacity of the white backdrop the rendered
--                               formula is composited over (default 0.9 =
--                               very slightly transparent; 0 = fully
--                               transparent body; frame/clipping remain)
--   vim.g.mathpreview_raster_scale how much larger raster images (png/jpg
--                               hover) are displayed than 1:1 pixels
--                               (default 5, further multiplied by the zoom;
--                               clamped to fit the window)
--   vim.g.mathpreview_padding  frame padding between border and content in
--                              screen pixels (default 12, clamped 0..200)
--   vim.g.mathpreview_border_width  frame border thickness in screen pixels
--                              (default 1, clamped 0..40; 0 = no border)
--   vim.g.mathpreview_border_radius  rounded corner radius in pixels
--                              (default 8, capped at half the frame size)
--   vim.g.mathpreview_border_color  border color as "#rgb" or "#rrggbb"
--                              (default: FloatBorder fg, else "#7f8c9f")
--   vim.g.mathpreview_margin   free margin between the framed image and the
--                              window's text area in text cells (default 1,
--                              clamped 0..50)
--   vim.g.mathpreview_cell     cell size override as {width, height} in
--                              pixels or "WxH"; checked before the cached
--                              native tty metadata and cached query result
--                              (clamped 1..512)
--   vim.g.mathpreview_query_timeout  each of two CSI fallback attempts in
--                              seconds (default 0.1, clamped 0.01..1). Linux
--                              tty pixel metadata bypasses the query entirely.
--   vim.g.mathpreview_timeout   per-command timeout in seconds (default 15)
--   vim.g.mathpreview_idle_timeout  seconds after leaving a subject until the
--                               displayed image is removed (Σ idle icon shows
--                               immediately on leaving; default 5, 0 = keep
--                               the Σ icon forever, no delayed removal)
--
-- Test hooks (used by the headless test suite, harmless otherwise):
--   M._emit           override to capture raw terminal output
--   M._cell_override  fixed {cell_width_px, cell_height_px}
--   M._* helpers      pure functions (extraction, conversion, math)
--
-- Note on the cell-size query: a short-lived child process asks the terminal
-- for its cell size (CSI 16t) while nvim's event loop is blocked inside
-- io.popen (otherwise nvim's TUI would consume the response).  It runs once
-- (result is cached until :resize), normally from the first auto preview
-- while the user is idle, and falls back to a 10×20 cell after 1 s if the
-- terminal does not answer.
local M = {}

local fn = vim.fn
local api = vim.api

local ESC_G = "\27_G"
local ST = "\27\\"

-- ---------------------------------------------------------------------------
-- config
-- ---------------------------------------------------------------------------
local function gvar(name, default)
  local v = vim.g["mathpreview_" .. name]
  if v == nil then
    return default
  end
  return v
end

local function notify(msg, level)
  vim.notify("MathPreview: " .. msg, level or vim.log.levels.WARN)
end

-- ---------------------------------------------------------------------------
-- zoom / background alpha / raster scale (runtime-adjustable config)
-- ---------------------------------------------------------------------------
-- zoom: display size multiplier for LaTeX renders.  Starts from
-- g:mathpreview_zoom (default 2), adjustable at runtime via <leader>y+/-
-- or :MathPreviewZoom.  Also multiplies the raster display scale.
M._zoom = nil
local function cur_zoom()
  return M._zoom or tonumber(gvar("zoom", 2.0)) or 2.0
end
M._cur_zoom = cur_zoom -- test hook

-- white backdrop opacity for rendered formulas (0 = skip the composite)
local function bg_alpha()
  return tonumber(gvar("bg_alpha", 0.9)) or 0
end
M._bg_alpha = bg_alpha -- test hook

-- raster (png/jpg) display scale at zoom 1
local function raster_scale()
  return tonumber(gvar("raster_scale", 5)) or 5
end
M._raster_scale = raster_scale -- test hook

-- ---------------------------------------------------------------------------
-- frame geometry (runtime-adjustable, all values clamped to sane bounds)
-- ---------------------------------------------------------------------------
-- Every previewed image is shown on a composited "card": the content sits
-- centered on a canvas of content + 2*(padding + border_width) pixels, the
-- card body is the semi-white backdrop (g:mathpreview_bg_alpha) with
-- antialiased rounded corners, stroked by a thin muted border.

local function clamp_int(v, default, lo, hi)
  local n = tonumber(v)
  if not n or n ~= n then
    return default
  end
  n = math.floor(n)
  if n < lo then
    return lo
  end
  if n > hi then
    return hi
  end
  return n
end

-- padding inside the border and the border thickness, both in screen px
local function frame_style()
  return clamp_int(gvar("padding", 12), 12, 0, 200),
    clamp_int(gvar("border_width", 1), 1, 0, 40)
end
M._frame_style = frame_style -- test hook

-- border color: "#rrggbb" (or "#rgb", expanded); muted fallback otherwise
local function frame_color()
  local c = gvar("border_color", nil)
  if type(c) == "string" then
    if c:match("^#[0-9a-fA-F]+$") and #c == 7 then
      return c:lower()
    end
    local r, g, b = c:match("^#(%x)(%x)(%x)$")
    if r then
      return ("#%s%s%s%s%s%s"):format(r, r, g, g, b, b):lower()
    end
  elseif c == nil then
    local ok, hl = pcall(api.nvim_get_hl, 0, { name = "FloatBorder", link = false })
    if ok and type(hl.fg) == "number" then
      return ("#%06x"):format(hl.fg)
    end
  end
  return "#7f8c9f"
end
M._frame_color = frame_color -- test hook

-- rounded corner radius, capped at half the (outer) frame size so the
-- roundrectangle draw stays valid even for tiny frames
local function frame_radius(w, h)
  local r = clamp_int(gvar("border_radius", 8), 8, 0, 1000)
  local cap = math.floor(math.min(w, h) / 2)
  return math.min(r, math.max(0, cap))
end
M._frame_radius = frame_radius -- test hook

-- external margin between the framed image and the text viewport, in cells
local function margin_cells()
  return clamp_int(gvar("margin", 1), 1, 0, 50)
end
M._margin_cells = margin_cells -- test hook

function M.zoom_set(z)
  z = tonumber(z)
  if not z then
    z = cur_zoom()
  end
  z = math.min(math.max(z, 0.5), 8)
  M._zoom = z
  notify(("zoom %.2f"):format(z), vim.log.levels.INFO)
  return z
end

-- ×1.25 / ÷1.25 zoom step from the mappings; re-renders from the pdf cache
function M.zoom_step(factor)
  M.zoom_set(cur_zoom() * factor)
  M.rerender()
end

-- ---------------------------------------------------------------------------
-- small utilities
-- ---------------------------------------------------------------------------
local function readfile(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_png(data)
  return data and #data > 24 and data:sub(1, 8) == "\137PNG\r\n\26\n"
end

-- PNG IHDR: signature(8) + len(4) + "IHDR"(4) + width(4) + height(4)
local function png_dims(data)
  if not is_png(data) then
    return nil
  end
  local w = data:byte(17) * 16777216 + data:byte(18) * 65536 + data:byte(19) * 256 + data:byte(20)
  local h = data:byte(21) * 16777216 + data:byte(22) * 65536 + data:byte(23) * 256 + data:byte(24)
  if w > 0 and h > 0 then
    return w, h
  end
  return nil
end

local B64CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64(data)
  local out = {}
  for i = 1, #data, 3 do
    local a, b, c = data:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local s = B64CHARS:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
      .. B64CHARS:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
      .. B64CHARS:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1)
      .. B64CHARS:sub(n % 64 + 1, n % 64 + 1)
    if not c then
      s = s:sub(1, b and 3 or 2) .. (b and "=" or "==")
    end
    out[#out + 1] = s
  end
  return table.concat(out)
end

local function gcmd(params, payload)
  return ESC_G .. params .. ";" .. (payload or "") .. ST
end

-- raw terminal output: write to /dev/tty so the bytes bypass nvim's stdout
-- buffering and the TUI's own output (same trick image.nvim uses).  When
-- /dev/tty is unavailable (nvim's UI/server split leaves the server process
-- without a controlling terminal), fall back to stdout — but the TUI sets
-- stdout O_NONBLOCK, so a multi-megabyte fullscreen image write fails part
-- way with EAGAIN and the picture is silently truncated.  Keep an ordered
-- queue and retry short/EAGAIN writes from the event loop instead.
local uv = vim.uv or vim.loop
local tty_fd = nil          -- /dev/tty fd once opened; false = stdout fallback
local write_queue = {}      -- whole APC units, written strictly in order
local pumping = false
local write_retries = 0
local write_drop_warned = false

-- The queue holds atomic units split at kitty APC boundaries: every
-- ESC_G ... ST sequence starts in one write unit instead of being deliberately
-- split across timer ticks. Payloads leave room for framing under a typical
-- 4 KiB write budget. Short writes still need ordered retries; this is not a
-- guarantee of OS-level atomicity or exclusion against the TUI's writer.
local function split_apc_units(data)
  if not data:find(ESC_G, 1, true) then
    return { data }
  end
  local units, start, pos = {}, 1, 1
  while true do
    local s = data:find(ESC_G, pos, true)
    if not s then
      break
    end
    if s > start then
      units[#units + 1] = data:sub(start, s - 1)
      start = s
    end
    pos = s + #ESC_G
  end
  units[#units + 1] = data:sub(start)
  -- sanity: each unit must hold balanced APCs (every ESC_G closed by ST);
  -- otherwise keep the blob whole rather than emit a partial packet
  for _, u in ipairs(units) do
    if select(2, u:gsub(ESC_G, "")) ~= select(2, u:gsub(ST, "")) then
      return { data }
    end
  end
  return units
end
M._split_apc_units = split_apc_units -- test hook

local function out_fd()
  if tty_fd == nil then
    local ok, fd = pcall(uv.fs_open, "/dev/tty", "w", 438)
    tty_fd = (ok and type(fd) == "number" and fd) or false
  end
  return tty_fd or 1
end

local function write_step()
  if pumping or #write_queue == 0 then
    return
  end
  pumping = true
  local wait = 0
  local s = write_queue[1]
  local ok, written, err = pcall(uv.fs_write, out_fd(), s, -1)
  if ok and written == #s then
    table.remove(write_queue, 1)
    write_retries = 0
    write_drop_warned = false
  elseif ok and type(written) == "number" and written > 0 then
    -- short write: retry the SAME unit; no later frame may overtake it
    write_queue[1] = s:sub(written + 1)
    write_retries = 0
  else
    -- EAGAIN / queue full ("EAGAIN: resource temporarily unavailable"):
    -- retry from the event loop, the terminal drains asynchronously.  On a
    -- hard error (or exhausted retries) abandon the remaining output and
    -- report it. A prior short write may already have exposed part of an APC;
    -- do not claim that dropping its remainder restores terminal state.
    local msg = (not ok) and tostring(written) or tostring(err or "")
    if msg:find("EAGAIN", 1, true) or msg:find("EWOULDBLOCK", 1, true) then
      write_retries = write_retries + 1
      if write_retries > 60000 then
        write_queue = {} -- terminal not accepting: give up, whole units only
        write_retries = 0
        if not write_drop_warned then
          write_drop_warned = true
          notify("kitty graphics output dropped (terminal stopped accepting writes)",
            vim.log.levels.ERROR)
        end
      end
      wait = 1
    else
      write_queue = {}
      write_retries = 0
      if not write_drop_warned then
        write_drop_warned = true
        notify("kitty graphics output dropped (write error: " .. msg .. ")",
          vim.log.levels.ERROR)
      end
    end
  end
  pumping = false
  if #write_queue > 0 then
    vim.defer_fn(write_step, wait)
  end
end

local function raw_out(data)
  for _, unit in ipairs(split_apc_units(data)) do
    write_queue[#write_queue + 1] = unit
  end
  write_step()
end

M._emit = raw_out

-- ---------------------------------------------------------------------------
-- cell size (native tty metadata, then bounded CSI 16t fallback)
-- ---------------------------------------------------------------------------
-- Native pixel metadata needs no process, query or input race. With a separate
-- Neovim TUI process, blocking Lua does not stop the TUI reading CSI responses;
-- it can beat the query child to the reply. Neither on_key nor TermResponse
-- exposed that reply in the tested build. Cache the result until VimResized.
local cell_cache = nil

-- Retry once, with a short configurable limit for each attempt.
--
-- timeout --foreground is essential: plain `timeout` puts the child into a
-- new process group, and a background process reading the tty is SIGTTIN-
-- stopped – dd would hang until timeout kills it and the query would ALWAYS
-- come up empty (1.2 s of dead time per session, wrong cell size afterwards).
local function query_cmd(read_fd, send)
  local timeout = tonumber(gvar("query_timeout", 0.1)) or 0.1
  if timeout ~= timeout then timeout = 0.1 end
  timeout = math.min(1, math.max(0.01, timeout))
  local dd = ('timeout --foreground %.3f dd bs=64 count=1 2>/dev/null '):format(timeout)
    .. read_fd
  return send .. '; o=$(' .. dd .. ' | od -An -tu1); '
    .. 'if [ -z "$o" ]; then ' .. send .. '; o=$(' .. dd .. ' | od -An -tu1); fi; '
    .. 'printf "%s\\n" "$o"'
end

-- io.popen("r") redirects the child's stdout to the pipe, so the query must
-- go out via stderr (inherited = the tty).  nvim's stdin carries the
-- O_NONBLOCK flag of the TUI's uv handle, so the child reopens the tty by
-- name (fresh fd, blocking) before reading the response.
function M._cell_from_winsize(rows, cols, pixel_w, pixel_h)
  if not rows or not cols or not pixel_w or not pixel_h
      or rows <= 0 or cols <= 0 or pixel_w <= 0 or pixel_h <= 0 then
    return nil
  end
  local w, h = math.floor(pixel_w / cols + 0.5), math.floor(pixel_h / rows + 0.5)
  if w ~= w or h ~= h or w < 1 or h < 1 or w > 512 or h > 512 then return nil end
  return { w, h }
end

local winsize_ffi
function M._native_cell()
  if #api.nvim_list_uis() == 0 or uv.os_uname().sysname ~= "Linux" then return nil end
  if not winsize_ffi then
    local ok, ffi = pcall(require, "ffi")
    if not ok then return nil end
    pcall(ffi.cdef, [[
      struct mathpreview_winsize {
        unsigned short rows, cols, pixel_w, pixel_h;
      };
      int ioctl(int fd, unsigned long request, ...);
    ]])
    winsize_ffi = ffi
  end
  local ok, result = pcall(function()
    local ws = winsize_ffi.new("struct mathpreview_winsize[1]")
    if winsize_ffi.C.ioctl(0, 0x5413, ws) ~= 0 then return nil end -- Linux TIOCGWINSZ
    return M._cell_from_winsize(tonumber(ws[0].rows), tonumber(ws[0].cols),
      tonumber(ws[0].pixel_w), tonumber(ws[0].pixel_h))
  end)
  return ok and result or nil
end

local warned_cell = false

function M.cell_size()
  if M._cell_override then
    M._cell_source = "test-override"
    return M._cell_override
  end
  -- public override is checked BEFORE the cache: it must bypass both the
  -- cached query result and the query itself
  local ov = gvar("cell", nil)
  if ov then
    local w, h
    if type(ov) == "table" then
      w, h = tonumber(ov[1]), tonumber(ov[2])
    elseif type(ov) == "string" then
      w, h = ov:match("^(%d+)%s*x%s*(%d+)$")
      w, h = tonumber(w), tonumber(h)
    end
    if w and h and w > 0 and h > 0 then
      M._cell_source = "override"
      return { clamp_int(w, 10, 1, 512), clamp_int(h, 20, 1, 512) }
    end
    if not warned_cell then
      warned_cell = true
      notify("invalid g:mathpreview_cell (use {width, height} or \"WxH\")")
    end
  end
  if cell_cache then
    return cell_cache
  end
  cell_cache = M._native_cell()
  M._cell_source = "ioctl"
  if not cell_cache then
    cell_cache = M._query_cell()
    M._cell_source = cell_cache and "query" or "fallback"
  end
  cell_cache = cell_cache or { 10, 20 }
  return cell_cache
end

function M._query_cell()
  local ok, tty = pcall(io.open, "/dev/tty", "r+")
  if ok and tty then
    tty:close()
  else
    tty = nil
  end
  -- without a tty there must at least be an attached TUI, else we would
  -- steal input from whatever terminal we were started from (headless)
  if not tty and #api.nvim_list_uis() == 0 then
    return nil
  end
  local cmd = tty and query_cmd('</dev/tty', 'printf "\\033[16t" >/dev/tty 2>/dev/null')
    or ('p=$(tty 2>/dev/null); ' .. query_cmd('< "$p"', 'printf "\\033[16t" >&2'))
  local f = io.popen(cmd, "r")
  if not f then
    return nil
  end
  local out = f:read("*a") or ""
  f:close()
  M._q_raw = out -- test hook: raw od output of the cell query
  -- od -tu1 gives the response as decimal byte values; decode
  -- ESC [ 6 ; <height> ; <width> t  (27 91 54 59 ... 59 ... 116)
  local nums = {}
  for n in out:gmatch("%d+") do
    nums[#nums + 1] = tonumber(n)
  end
  for i = 1, #nums - 2 do
    if nums[i] == 54 and nums[i + 1] == 59 then -- "6;"
      local j, h = i + 2, 0
      while j <= #nums and nums[j] >= 48 and nums[j] <= 57 do
        h = h * 10 + nums[j] - 48
        j = j + 1
      end
      if j <= #nums and nums[j] == 59 then -- ";"
        j = j + 1
        local w = 0
        while j <= #nums and nums[j] >= 48 and nums[j] <= 57 do
          w = w * 10 + nums[j] - 48
          j = j + 1
        end
        if j <= #nums and nums[j] == 116 and h > 0 and w > 0 then
          return { w, h }
        end
      end
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- kitty graphics: transmit (chunked base64) / place / delete
-- ---------------------------------------------------------------------------
local CHUNK = 3072 -- leave room for APC framing within a 4 KiB write budget

-- returns the full escape sequence for transmitting a PNG (testable)
function M.transmit(id, png)
  local enc = b64(png)
  local n = math.max(1, math.ceil(#enc / CHUNK))
  local parts = {}
  for i = 1, n do
    local chunk = enc:sub((i - 1) * CHUNK + 1, i * CHUNK)
    local m = (i < n) and 1 or 0
    local params
    if i == 1 then
      params = ("a=t,f=100,i=%d,q=1,m=%d"):format(id, m)
    else
      params = ("q=1,m=%d"):format(m)
    end
    parts[i] = gcmd(params, chunk)
  end
  return table.concat(parts)
end

-- screen cell (1-based row/col in screen coordinates, tabline included –
-- win_screenpos() documents that the first window sits at row 2 when a
-- tabline is shown, so screen rows map 1:1 onto terminal rows)
local function cursor_cell()
  local pos = fn.screenpos(0, fn.line("."), fn.col("."))
  if pos.row and pos.row > 0 then
    return pos.row, pos.col
  end
  return nil
end

-- build the escape sequence that places image id so that its top-left
-- pixel lands at (x, y) in terminal pixels.  The terminal places at the
-- *cursor position*, so: move the cursor (CUP), place with C=1 (no cursor
-- movement by the placement), then move the cursor back to where nvim
-- thinks it is.  cols/rows (raster images) additionally scale the image to
-- that many screen cells (kitty c=/r=).
--
-- The forward CUP is emitted UNCONDITIONALLY: (row0, col0) derives from the
-- window geometry alone, never from the cursor.  cursor_cell() can fail
-- transiently (screenpos row 0, e.g. around folds / auto-trigger timing);
-- skipping the forward CUP in that case would place the image at the
-- terminal cursor instead — an equation in the upper area then shows the
-- hourglass slightly inset from the upper-left until the render replaces
-- it.  Only the cursor-restore CUP stays conditional.
function M._place_seq(id, x, y, cols, rows)
  local cw, chh = unpack(M.cell_size())
  x = math.max(0, math.floor(x + 0.5))
  y = math.max(0, math.floor(y + 0.5))
  local col0 = math.floor(x / cw) + 1
  local row0 = math.floor(y / chh) + 1
  local X = x - (col0 - 1) * cw
  local Y = y - (row0 - 1) * chh
  local params = ("a=p,i=%d,p=%d,q=1,C=1,X=%d,Y=%d"):format(id, M._placement_id, X, Y)
  if cols and rows and cols > 1 and rows > 1 then
    params = params .. (",c=%d,r=%d"):format(cols, rows)
  end
  local out = {}
  local cr, cc = cursor_cell()
  out[#out + 1] = string.format("\27[%d;%dH", row0, col0)
  out[#out + 1] = gcmd(params)
  if cr then
    out[#out + 1] = string.format("\27[%d;%dH", cr, cc)
  end
  -- diagnostic: last placement sequence and whether the cursor was known
  M._last_place = { id = id, row0 = row0, col0 = col0,
    x = x, y = y, cursor = cr and { cr, cc } or nil }
  return table.concat(out)
end

-- ---------------------------------------------------------------------------
-- kitty ownership model
-- ---------------------------------------------------------------------------
-- The preview allocates all image ids from a session-unique random range
-- (M._id_base), so its delete commands can never hit images that other
-- terminal applications placed: deletes always name preview-owned ids.
-- Icons (hourglass base+1, bug base+2, sigma base+4) transmit once and stay
-- cached; error hints and rendered content get fresh ids and their data is
-- freed when superseded.  There is exactly ONE preview-owned placement at
-- any instant, always using the same explicit placement id (re-placing the
-- same image id + placement id replaces it without flicker, per protocol).
M._id_base = 0
M._owned = {}       -- image id -> "icon" | "real" (data present in terminal)
M._placed = nil     -- { id = ... } currently placed preview image
M._placement_id = 1 -- stable explicit placement id (must be 1 .. 2^32-1)

local reset_icon_flags -- forward declaration (defined with the icons)

local function id_base()
  if M._id_base == 0 then
    -- Avoid small application IDs without reseeding Lua's shared RNG.
    -- Random namespacing greatly reduces collisions; the protocol does not
    -- provide an exclusive client-owned namespace.
    local ok, bytes = pcall(uv.random, 4)
    local slot
    if ok and type(bytes) == "string" and #bytes == 4 then
      local a, b, c, d = bytes:byte(1, 4)
      slot = ((a * 256 + b) * 256 + c) * 256 + d
    else
      slot = math.floor(uv.hrtime() / 1000) + uv.os_getpid() * 2654435761
    end
    M._id_base = 67108864 + (slot % 268435456) * 8
  end
  return M._id_base
end

local function next_real_id()
  M._id = (M._id or (id_base() + 7)) + 1
  return M._id
end

-- remove one placement of an owned image; lowercase d=i keeps the image
-- data cached so it can be re-placed without retransmit, uppercase d=I
-- frees it (used when the image is superseded for good)
local function delete_placement_seq(id, free)
  return gcmd(("a=d,d=%s,i=%d,p=%d,q=1"):format(free and "I" or "i", id, M._placement_id))
end

-- remove an owned image entirely (all placements + data)
local function delete_image_seq(id)
  return gcmd(("a=d,d=I,i=%d,q=1"):format(id))
end

-- Shared replacement routine for every transition: icons (hourglass, bug,
-- sigma), error hints, rendered content, cycle and cached re-place.
--   png      payload to transmit; nil when the data is already in the
--            terminal (never called with nil for freed data — callers
--            check M._owned first)
--   kind     "icon" (data stays cached) or "real" (tracked for freeing)
--   free_id  optional id of a preview-owned real image whose data is
--            superseded and must be freed in the same atomic write
-- Leaves exactly one preview-owned placement on screen; never touches
-- images owned by other terminal applications.
local function transition(new_id, png, x, y, cols, rows, kind, free_id)
  local out = {}
  local placed = M._placed
  if placed and placed.id ~= new_id then
    -- lowercase: the previous image's data stays cached (icons are
    -- re-shown constantly; superseded content data is freed below or on
    -- the next teardown)
    out[#out + 1] = delete_placement_seq(placed.id, false)
  end
  if free_id and free_id ~= new_id and M._owned[free_id] == "real" then
    out[#out + 1] = delete_image_seq(free_id)
    M._owned[free_id] = nil
  end
  if png then
    out[#out + 1] = M.transmit(new_id, png)
    M._owned[new_id] = kind
  end
  out[#out + 1] = M._place_seq(new_id, x, y, cols, rows)
  M._placed = { id = new_id }
  M._visible = true
  M._emit(table.concat(out))
end

-- remove every preview-owned image (placements AND data); never touches
-- images owned by other terminal applications.  Used by clear, toggle-off,
-- the idle teardown and VimLeavePre.
local function teardown_owned()
  local out = {}
  for id in pairs(M._owned) do
    out[#out + 1] = delete_image_seq(id)
  end
  M._owned = {}
  M._placed = nil
  M._visible = false
  reset_icon_flags() -- icon data was freed: icons must be retransmitted
  if #out > 0 then
    M._emit(table.concat(out))
  end
end

-- free superseded content data that is neither placed nor referenced by
-- the live state (e.g. the real image behind a failed re-render)
local function sweep_orphans()
  local placed = M._placed
  local out = {}
  for id, k in pairs(M._owned) do
    if k == "real" and id ~= (placed and placed.id)
        and not (M.state and M.state.id == id) then
      out[#out + 1] = delete_image_seq(id)
      M._owned[id] = nil
    end
  end
  if #out > 0 then
    M._emit(table.concat(out))
  end
end

-- ---------------------------------------------------------------------------
-- geometry (pure helpers, injectable for tests)
-- ---------------------------------------------------------------------------
-- pixel rect of a window's BUFFER TEXT viewport, from the raw getwininfo
-- fields: winrow/wincol (1-based screen position of the window's top-left
-- corner, tabline included), width/height (which exclude the statusline
-- and, for height, the winbar), textoff (sign/line-number/fold columns in
-- front of the text) and winbar (the winbar row sits between the window
-- origin and the first buffer row)
function M._win_viewport_px(winrow, wincol, width, height, textoff, winbar,
    cellw, cellh)
  textoff = textoff or 0
  local x = (wincol - 1 + textoff) * cellw
  local y = (winrow - 1 + ((winbar == 1) and 1 or 0)) * cellh
  local w = math.max(1, (width or 1) - textoff) * cellw
  local h = math.max(1, height or 1) * cellh
  return x, y, w, h
end

-- current window's buffer text viewport in terminal pixels (gutter-aware:
-- active split origin, number/sign/fold columns, winbar; statusline is
-- already excluded by the window height).  Floating windows report their
-- own screen position and textoff.
function M._window_px(win)
  local cw, chh = unpack(M.cell_size())
  local wid = win and (win == 0 and fn.win_getid() or win) or fn.win_getid()
  local info = fn.getwininfo(wid)
  info = info and info[1] or nil
  if not info then
    return 0, 0, cw, chh -- window vanished: bounded fallback
  end
  return M._win_viewport_px(info.winrow, info.wincol, info.width,
    info.height, info.textoff, info.winbar, cw, chh)
end

-- content budget inside a viewport: the external margin (text cells) and
-- the frame (padding + border on both sides) are subtracted BEFORE any
-- scaling; never negative/NaN even for tiny windows
function M._content_avail(vw, vh, cellw, cellh)
  local pad, bw = frame_style()
  local margin = margin_cells()
  return math.max(1, vw - 2 * (cellw * margin + pad + bw)),
    math.max(1, vh - 2 * (cellh * margin + pad + bw))
end

-- corner idx (0..3: UR, LR, LL, UL) for an image of w×h px inside win.
-- Index 0 is the default (upper RIGHT); cycle order UR → LR → LL → UL.
function M._corner_pos(idx, w, h, win, cellw, cellh)
  local n = margin_cells()
  local m = cellw * n
  local mv = cellh * n
  local xs = { win.x + m, win.x + win.w - w - m }
  local ys = { win.y + mv, win.y + win.h - h - mv }
  local i = idx % 4
  local x = (i <= 1) and xs[2] or xs[1]          -- UR,LR right; LL,UL left
  local y = (i == 0 or i == 3) and ys[1] or ys[2] -- UR,UL top; LR,LL bottom
  -- keep the start cell inside the window even for oversized images
  x = math.min(math.max(x, win.x + m), win.x + win.w - cellw)
  y = math.min(math.max(y, win.y + mv), win.y + win.h - cellh)
  return x, y
end

-- center a dw×dh canvas in a viewport at (vx, vy) sized vw×vh; clamped so
-- the top-left stays at/below the viewport origin for oversized images
function M._center_in(vx, vy, vw, vh, dw, dh)
  return vx + math.max(0, math.floor((vw - dw) / 2)),
    vy + math.max(0, math.floor((vh - dh) / 2))
end

-- ---------------------------------------------------------------------------
-- frame card drawing (ImageMagick argv builders, pure for tests)
-- ---------------------------------------------------------------------------
-- outer framed canvas size for a content image of cw×ch px
local function frame_outer(cw, ch)
  local pad, bw = frame_style()
  return cw + 2 * (pad + bw), ch + 2 * (pad + bw)
end
M._frame_outer = frame_outer -- test hook

-- argv that draws the card (semi-white rounded body + border) onto an
-- empty w×h canvas; the stroked path is inset by bw/2 so the border lies
-- fully inside the canvas
function M._card_argv(w, h)
  local _, bw = frame_style()
  local color = frame_color()
  local r = frame_radius(w, h)
  local inset = bw / 2
  local args = {
    "-size", ("%dx%d"):format(w, h), "xc:none",
    "-fill", ("rgba(255,255,255,%g)")
      :format(math.min(math.max(bg_alpha(), 0), 1)),
  }
  if bw > 0 then
    args[#args + 1] = "-stroke"
    args[#args + 1] = color
    args[#args + 1] = "-strokewidth"
    args[#args + 1] = tostring(bw)
  end
  args[#args + 1] = "-draw"
  args[#args + 1] = ("roundrectangle %g,%g %g,%g %g,%g"):format(
    inset, inset, w - 1 - inset, h - 1 - inset, r, r)
  return args
end

-- full convert argv compositing the content (content_args produce exactly
-- one image: a file path or a scaled/drawn canvas) centered over the card
function M._decorate_argv(content_args, cw, ch, out)
  local W, H = frame_outer(cw, ch)
  local args = { "convert", "(" }
  for _, a in ipairs(M._card_argv(W, H)) do
    args[#args + 1] = a
  end
  args[#args + 1] = ")"
  args[#args + 1] = "("
  for _, a in ipairs(content_args) do
    args[#args + 1] = a
  end
  args[#args + 1] = ")"
  args[#args + 1] = "-gravity"
  args[#args + 1] = "center"
  args[#args + 1] = "-compose"
  args[#args + 1] = "over"
  args[#args + 1] = "-composite"
  -- Clip the content too: with zero padding it can otherwise cover the
  -- rounded card's transparent corners.
  local radius = frame_radius(W, H)
  for _, a in ipairs({
    "(", "-size", ("%dx%d"):format(W, H), "xc:none",
    "-fill", "white", "-stroke", "none", "-draw",
    ("roundrectangle 0,0 %d,%d %d,%d"):format(W - 1, H - 1, radius, radius),
    ")", "-alpha", "on", "-compose", "DstIn", "-composite",
  }) do
    args[#args + 1] = a
  end
  args[#args + 1] = out
  return args
end

-- read back a decorated png; returns data, outer w, h or nil
local function read_decorated(path)
  local d = readfile(path)
  local w, h
  if d then
    w, h = png_dims(d)
  end
  if d and w then
    return d, w, h
  end
  return nil
end

-- pixels per LaTeX point: one 12pt em is drawn one cell tall
local function px_per_pt()
  return M.cell_size()[2] / 12
end

-- scale factor to fit wpt×hpt (points) into avail×avail px
function M._fit_scale(wpt, hpt, ppp, availw, availh)
  local s = math.min(availw / (wpt * ppp), availh / (hpt * ppp))
  return math.max(s, 0.01)
end

-- ---------------------------------------------------------------------------
-- extraction: math under the cursor
-- ---------------------------------------------------------------------------
local MATH_ENVS = {
  ["equation"] = 1, ["align"] = 1, ["alignat"] = 1, ["gather"] = 1,
  ["multline"] = 1, ["flalign"] = 1, ["eqnarray"] = 1, ["displaymath"] = 1,
  ["math"] = 1, ["cases"] = 1, ["split"] = 1, ["aligned"] = 1,
  ["gathered"] = 1, ["alignedat"] = 1, ["array"] = 1, ["matrix"] = 1,
  ["pmatrix"] = 1, ["bmatrix"] = 1, ["vmatrix"] = 1, ["Bmatrix"] = 1,
  ["Vmatrix"] = 1, ["smallmatrix"] = 1, ["subequations"] = 1, ["cd"] = 1,
  ["tikzpicture"] = 1,
}
local INNER_MATH_ENVS = {
  cases = true, split = true, aligned = true, gathered = true, alignedat = true,
  array = true, matrix = true, pmatrix = true, bmatrix = true, vmatrix = true,
  Bmatrix = true, Vmatrix = true, smallmatrix = true, cd = true,
}

-- \begin{env} ... \end{env} around the cursor (searches upward for the
-- closest opening whose matching closing is at/after the cursor)
function M._find_env(lines, lnum, col)
  for l = lnum, 1, -1 do
    local line = lines[l]
    local limit = (l == lnum) and col or #line
    local bs, be, name, pos = nil, nil, nil, 1
    while true do
      local s, e, n = line:find("\\begin%{([%w*]+)%}", pos)
      if not s or s > limit then
        break
      end
      bs, be, name, pos = s, e, n, e + 1
    end
    if bs and MATH_ENVS[name:gsub("%*$", "")] then
      -- find the matching \end{name} from the opening onwards
      local end_line, end_s, end_e = nil, nil, nil
      local ml, mpos = l, be + 1
      while ml <= #lines do
        local s2, e2 = lines[ml]:find("\\end%{" .. name:gsub("%*", "%%*") .. "%}", mpos)
        if s2 then
          end_line, end_s, end_e = ml, s2, e2
          break
        end
        ml, mpos = ml + 1, 1
      end
      local inside = end_line ~= nil
        and ((l < lnum) or (bs <= col))          -- opening at/before cursor
        and ((end_line > lnum)                   -- closing after the cursor line
          or (end_line == lnum and end_s >= col)) -- or after the cursor column
      if inside then
        local parts
        if end_line == l then
          parts = { line:sub(be + 1, end_s - 1) }
        else
          parts = { line:sub(be + 1) }
          for m = l + 1, end_line - 1 do
            parts[#parts + 1] = lines[m]
          end
          parts[#parts + 1] = lines[end_line]:sub(1, end_s - 1)
        end
        return { code = table.concat(parts, "\n"), env = name }
      end
      -- opening found but cursor outside it → keep searching upward
    end
  end
  return nil
end

-- a (multi-line) delimited block around the cursor, e.g. "$$" or "$"
function M._find_delim_block(lines, lnum, col, marker)
  local len = #marker
  local parity, open = false, nil
  for l = 1, lnum do
    local limit = (l == lnum) and col or #lines[l]
    local pos = 1
    while true do
      local s, e = lines[l]:find(marker, pos, true)
      if not s or s > limit then
        break
      end
      if parity then
        parity = false
      else
        parity = true
        open = { l = l, after = e + 1 }
      end
      pos = e + 1
    end
  end
  if not parity then
    return nil
  end
  -- closing marker from the cursor onwards
  local close, l, pos = nil, lnum, col + 1
  while l <= #lines do
    local s, e = lines[l]:find(marker, pos, true)
    if not s then
      l, pos = l + 1, 1
    elseif open.l == l and e < open.after then
      pos = e + 1 -- same marker we opened with
    else
      close = { l = l, before = s - 1 }
      break
    end
  end
  if not close then
    return nil
  end
  local parts
  if open.l == close.l then
    parts = { lines[open.l]:sub(open.after, close.before) }
  else
    parts = { lines[open.l]:sub(open.after) }
    for m = open.l + 1, close.l - 1 do
      parts[#parts + 1] = lines[m]
    end
    parts[#parts + 1] = lines[close.l]:sub(1, close.before)
  end
  return { code = table.concat(parts, "\n") }
end

-- single-line $...$, \(...\), \[...\] containing the cursor column
function M._find_inline(line, col)
  if not line then
    return nil
  end
  local spans = {}
  -- $ pairs (skipping \$)
  local dollars, pos = {}, 1
  while true do
    local s = line:find("$", pos, true)
    if not s then
      break
    end
    if line:sub(s - 1, s - 1) ~= "\\" then
      dollars[#dollars + 1] = s
    end
    pos = s + 1
  end
  for k = 1, #dollars - 1, 2 do
    spans[#spans + 1] = { dollars[k], dollars[k + 1], 1, "$" }
  end
  -- \(...\) and \[...\]
  for _, pair in ipairs({ { "\\(", "\\)" }, { "\\[", "\\]" } }) do
    local p = 1
    while true do
      local s = line:find(pair[1], p, true)
      if not s then
        break
      end
      local e = line:find(pair[2], s + 2, true)
      if e then
        spans[#spans + 1] = { s, e, 2, pair[1] }
        p = e + 1
      else
        p = s + 1
      end
    end
  end
  for _, sp in ipairs(spans) do
    -- col == sp[2]+1 catches "just finished typing the formula"
    if col >= sp[1] and col <= sp[2] + 1 then
      local inner = line:sub(sp[1] + sp[3], sp[2] - 1)
      if inner ~= "" and not inner:find("%$") then
        return inner, sp[4]
      end
    end
  end
  return nil
end

-- inlined from ~/conf/tex/replace-combining.sh
local COMBINING = {
  ["⃗"] = "vec", ["̲"] = "ul", ["̅"] = "ol",
  ["̂"] = "hat", ["̇"] = "dot", ["̈"] = "ddot", ["̃"] = "tilde",
}
function M._apply_combining(s)
  for cc, cmd in pairs(COMBINING) do
    s = s:gsub("(.)" .. cc, "\\" .. cmd .. "{%1}")
  end
  return s
end

-- ---------------------------------------------------------------------------
-- extraction: python / julia expression → LaTeX
-- ---------------------------------------------------------------------------
local GREEK = {
  "alpha", "beta", "gamma", "delta", "epsilon", "varepsilon", "zeta",
  "eta", "theta", "vartheta", "iota", "kappa", "lambda", "mu", "nu",
  "xi", "pi", "rho", "sigma", "tau", "upsilon", "phi", "varphi", "chi",
  "psi", "omega", "Gamma", "Delta", "Theta", "Lambda", "Xi", "Pi",
  "Sigma", "Upsilon", "Phi", "Psi", "Omega",
}
local FUNCS = {
  "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "sinh", "cosh",
  "tanh", "asinh", "acosh", "atanh", "exp", "log", "ln", "log2", "log10",
  "min", "max", "det", "sum", "prod", "gcd", "lcm",
}

function M._expr_to_latex(line)
  local s = (line or ""):match("^%s*(.-)%s*$")
  -- strip REPL prompts
  s = s:gsub("^In %[[%d]+%]:%s*", "")
  s = s:gsub("^%.%.%.%s*", "")
  s = s:gsub("^>>>%s*", "")
  s = s:gsub("^julia>%s*", "")
  if s == "" or s:match("^#") then
    return nil
  end
  -- only "mathy" lines (operator / digit / known name) to avoid garbage
  local signal = s:match("[%d%^%*_%+=/%(%)%%]") ~= nil
  if not signal then
    for _, w in ipairs({
      "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta",
      "iota", "kappa", "lambda", "mu", "nu", "xi", "pi", "rho", "sigma",
      "tau", "phi", "chi", "psi", "omega", "sqrt", "sin", "cos", "tan",
      "exp", "log", "ln", "abs", "det", "min", "max", "sum",
    }) do
      if s:find("%f[%a]" .. w .. "%f[%A]") then
        signal = true
        break
      end
    end
  end
  if not signal then
    return nil
  end
  -- unicode operators (julia)
  for k, v in pairs({
    ["√"] = "\\sqrt ", ["π"] = "\\pi ", ["≈"] = "\\approx ",
    ["≤"] = "\\leq ", ["≥"] = "\\geq ", ["≠"] = "\\neq ",
    ["±"] = "\\pm ", ["·"] = "\\cdot ", ["×"] = "\\times ",
    ["∞"] = "\\infty ", ["∈"] = "\\in ", ["∑"] = "\\sum ",
    ["∏"] = "\\prod ", ["∂"] = "\\partial ",
  }) do
    s = s:gsub(k, v)
  end
  -- x**(n+1) → x^{n+1}, x**2 → x^{2}
  s = s:gsub("%*%*%b()", function(m)
    return "^{" .. m:sub(4, -2) .. "}"
  end)
  s = s:gsub("%*%*([%w%.]+)", "^{%1}")
  -- sqrt(x) → \sqrt{x}, abs(x) → |x|
  s = s:gsub("sqrt%s*%b()", function(m)
    return "\\sqrt{" .. m:sub(m:find("%(") + 1, -2) .. "}"
  end)
  s = s:gsub("abs%s*%b()", function(m)
    return "|" .. m:sub(m:find("%(") + 1, -2) .. "|"
  end)
  -- julia subscript call syntax x_(i,j) → x_{i,j}
  s = s:gsub("_%b()", function(m)
    return "_{" .. m:sub(3, -2) .. "}"
  end)
  -- greek names → \name (word-bounded, so "pi" in "spin" is untouched)
  for _, name in ipairs(GREEK) do
    s = s:gsub("%f[%a]" .. name .. "%f[%A]", "\\" .. name .. " ")
  end
  -- function names → \name
  for _, name in ipairs(FUNCS) do
    s = s:gsub("%f[%a]" .. name .. "%f[%A]", "\\" .. name)
  end
  -- relations
  s = s:gsub("!=", "\\neq ")
  s = s:gsub("<=", "\\le ")
  s = s:gsub(">=", "\\ge ")
  s = s:gsub("'", "^{\\prime}")
  -- remaining * → \cdot
  s = s:gsub("%*", "\\cdot ")
  return s
end

-- ---------------------------------------------------------------------------
-- extraction: CSV / TSV → tabular document
-- ---------------------------------------------------------------------------
local function parse_delim(text, sep)
  if #text > 200000 then
    text = text:sub(1, 200000)
  end
  local rows, field, row, inq = {}, "", {}, false
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if inq then
      if c == '"' then
        if text:sub(i + 1, i + 1) == '"' then
          field = field .. '"'
          i = i + 1
        else
          inq = false
        end
      else
        field = field .. c
      end
    elseif c == '"' then
      inq = true
    elseif c == sep then
      row[#row + 1] = field
      field = ""
    elseif c == "\r" then
      -- ignore
    elseif c == "\n" then
      row[#row + 1] = field
      field = ""
      if #row > 1 or (row[1] and row[1] ~= "") then
        rows[#rows + 1] = row
      end
      row = {}
    else
      field = field .. c
    end
    i = i + 1
  end
  row[#row + 1] = field
  if #row > 1 or (row[1] and row[1] ~= "") then
    rows[#rows + 1] = row
  end
  return rows
end

-- Escape raw text for a LaTeX *text-mode* context (table cells).  '^' and
-- '~' have no safe "\char" form in text mode ('\^' is the circumflex ACCENT
-- and '~' is a non-breaking space), so they map to the dedicated literal
-- commands; '\' must not become '\\' (a tabular row break), so it becomes
-- \textbackslash.  Backslash-specials first, then the replacements.
local function latex_escape(s)
  s = s:gsub("[\\&%%$#_{}]", "\\%0")
  s = s:gsub("%^", "\\textasciicircum{}")
  s = s:gsub("~", "\\textasciitilde{}")
  return s
end

function M._table_document(text, sep)
  local rows = parse_delim(text, sep)
  if #rows == 0 then
    return nil
  end
  local ncol = 1
  for _, r in ipairs(rows) do
    ncol = math.max(ncol, #r)
  end
  local parts = {
    "\\documentclass[preview,border=2pt]{standalone}",
    "\\usepackage{amsmath}",
    "\\begin{document}",
    "\\small",
    "\\begin{tabular}{|" .. ("l|"):rep(ncol) .. "}",
    "\\hline",
  }
  for i, r in ipairs(rows) do
    local cells = {}
    for c = 1, ncol do
      local v = latex_escape(r[c] or "")
      if i == 1 then
        v = "\\textbf{" .. v .. "}"
      end
      cells[#cells + 1] = v
    end
    parts[#parts + 1] = table.concat(cells, " & ") .. " \\\\"
    parts[#parts + 1] = "\\hline"
  end
  parts[#parts + 1] = "\\end{tabular}"
  parts[#parts + 1] = "\\end{document}"
  return table.concat(parts, "\n")
end

-- ---------------------------------------------------------------------------
-- documents
-- ---------------------------------------------------------------------------
local function texdir()
  return vim.fn.expand(gvar("texdir", "~/conf/tex"))
end

function M._latex_document(code, opts)
  opts = opts or {}
  local minimal = opts.profile == "minimal"
  local classopts = opts.tikz and "preview,tikz" or "preview,varwidth"
  local pre = {
    "\\documentclass[" .. classopts .. "]{standalone}",
    "\\usepackage{amsmath}",
    "\\usepackage{amssymb}",
  }
  if not minimal then
    pre[#pre + 1] = "\\usepackage{greek}"
    pre[#pre + 1] = "\\usepackage{upgreek}"
  end
  local extra = gvar("preamble", nil)
  if extra then
    for _, l in ipairs(vim.split(extra, "\n")) do
      if l ~= "" then
        pre[#pre + 1] = l
      end
    end
  end
  if opts.tikz and not minimal then
    pre[#pre + 1] = "\\input{" .. texdir() .. "/tikz.tex}"
  end
  pre[#pre + 1] = "\\begin{document}"
  pre[#pre + 1] = code
  pre[#pre + 1] = "\\end{document}"
  return table.concat(pre, "\n")
end

-- ---------------------------------------------------------------------------
-- preamble profiles (measured speed fix)
-- ---------------------------------------------------------------------------
-- The full XeLaTeX wrapper (greek.sty chain: unicode-math, logix, mathtools,
-- physics, fontawesome5, ...) costs ~2.6 s per compile; amsmath+amssymb
-- under pdfLaTeX compiles the same plain-ASCII documents in ~0.9 s.  But
-- greek.sty macros and literal Unicode fail hard on the light path, so
-- 'auto' probes the extracted content against an ALLOWLIST (never a
-- blacklist of greek-specific macros): any unknown user macro, any
-- non-standard environment or any non-ASCII byte routes the subject to the
-- full XeLaTeX wrapper.  User packages (g:mathpreview_preamble) are kept
-- verbatim and force the full wrapper under 'auto' - never silently
-- replaced.
--
-- g:mathpreview_preamble_mode: 'auto' (default) | 'full' | 'minimal'.
--   'full'    always the original wrapper, engine xelatex, no fallback.
--   'minimal' explicitly the light wrapper (pdflatex for pure-ASCII
--             content, else xelatex); no automatic upgrade - failures show
--             the error UI (compatibility is the user's explicit choice).
--   'auto'    light path only for allowlist-probed content, else full; one
--             full-XeLaTeX retry when a compile failure is plausibly
--             preamble-fixable (see log_recoverable in the render section).
local PREAMBLE_MODES = { auto = true, full = true, minimal = true }
local preamble_mode_warned = false

local function preamble_mode()
  local v = vim.g.mathpreview_preamble_mode
  if v == nil then
    return "auto"
  end
  if PREAMBLE_MODES[v] then
    return v
  end
  if not preamble_mode_warned then
    preamble_mode_warned = true
    notify(("mathpreview_preamble_mode = %s is not 'auto'/'full'/'minimal'"
      .. " - using 'auto'"):format(tostring(v)))
  end
  return "auto"
end

-- pure ASCII?  any byte >= 0x80 needs the Unicode-capable XeLaTeX path
local function ascii_only(s)
  return (s or ""):find("[\128-\255]") == nil
end

-- macros available under the light wrapper: LaTeX kernel + amsmath +
-- amssymb (+ tabular/table helpers used by _table_document).  Conservative
-- by construction: when in doubt leave a name out - unknown names simply
-- route to the full wrapper.  Single-character escapes (\, \; \\ \{ ...) are
-- classic TeX and always safe, so only \word names are listed here.
local MINIMAL_MACROS = {}
for _, w in ipairs({
  -- greek letters (standard LaTeX, not the greek.sty package)
  "alpha", "beta", "gamma", "delta", "epsilon", "varepsilon", "zeta",
  "eta", "theta", "vartheta", "iota", "kappa", "lambda", "mu", "nu", "xi",
  "pi", "varpi", "rho", "varrho", "sigma", "varsigma", "tau", "upsilon",
  "phi", "varphi", "chi", "psi", "omega",
  "Gamma", "Delta", "Theta", "Lambda", "Xi", "Pi", "Sigma", "Upsilon",
  "Phi", "Psi", "Omega",
  -- relations / symbols
  "leq", "le", "geq", "ge", "equiv", "neq", "ne", "sim", "simeq", "approx",
  "cong", "asymp", "propto", "prec", "preceq", "succ", "succeq", "ll",
  "gg", "subset", "subseteq", "supset", "supseteq", "subsetneq",
  "supsetneq", "in", "ni", "notin", "cap", "cup", "uplus", "sqcap",
  "sqcup", "vee", "wedge", "land", "lor", "setminus", "emptyset",
  "varnothing", "top", "bot", "models", "vdash", "dashv", "neg", "lnot",
  "forall", "exists", "nexists", "complement", "surd", "angle", "backslash",
  "aleph", "beth", "gimel", "dalet", "hbar", "hslash", "ell", "imath",
  "jmath", "wp", "Re", "Im", "mho", "prime", "backprime", "circ", "bullet",
  "star", "ast", "oplus", "ominus", "otimes", "oslash", "odot", "dagger",
  "ddagger", "amalg", "cdots", "dots", "ldots", "vdots", "ddots", "dotsc",
  "dotsb", "dotsm", "dotsi", "infty", "partial", "nabla", "sum", "prod",
  "coprod", "int", "iint", "iiint", "oint", "bigcup", "bigcap", "bigvee",
  "bigwedge", "bigsqcup", "biguplus", "bigotimes", "bigoplus", "bigodot",
  -- arrows
  "to", "rightarrow", "leftarrow", "Rightarrow", "Leftarrow",
  "leftrightarrow", "Leftrightarrow", "mapsto", "longmapsto",
  "longrightarrow", "longleftarrow", "hookrightarrow", "hookleftarrow",
  "uparrow", "downarrow", "Uparrow", "Downarrow", "nearrow", "searrow",
  "swarrow", "nwarrow", "overleftarrow", "overrightarrow",
  "overleftrightarrow", "underleftarrow", "underrightarrow",
  "underleftrightarrow", "xleftarrow", "xrightarrow",
  -- operators / named functions
  "lim", "limsup", "liminf", "sup", "inf", "max", "min", "det", "dim",
  "ker", "deg", "exp", "log", "ln", "lg", "sin", "cos", "tan", "cot",
  "sec", "csc", "sinh", "cosh", "tanh", "coth", "arcsin", "arccos",
  "arctan", "arg", "gcd", "Pr", "bmod", "pmod",
  -- delimiters / sizes
  "left", "right", "middle", "big", "Big", "bigg", "Bigg", "bigl", "bigr",
  "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr", "langle", "rangle",
  "lceil", "rceil", "lfloor", "rfloor", "vert", "Vert", "lvert", "lVert",
  "brace", "brack", "displaystyle", "textstyle", "scriptstyle",
  "scriptscriptstyle",
  -- accents / over-unders
  "hat", "bar", "vec", "dot", "ddot", "tilde", "widehat", "widetilde",
  "overline", "underline", "overbrace", "underbrace", "overset",
  "underset", "stackrel", "substack", "atop",
  -- constructs / fonts / text
  "frac", "dfrac", "tfrac", "cfrac", "binom", "dbinom", "tbinom", "sqrt",
  "mathbf", "mathrm", "mathit", "mathsf", "mathtt", "mathcal", "mathbb",
  "mathfrak", "boldsymbol", "text", "textbf", "textit", "texttt", "textrm",
  "emph", "underline", "quad", "qquad", "thinspace", "enspace",
  "ensuremath", "label", "tag", "notag", "nonumber", "ref", "eqref",
  -- table path (_table_document)
  "hline", "small", "textbf", "begin", "end", "textasciicircum",
  "textasciitilde", "textbackslash", "cdot", "times", "div", "pm", "mp",
  "operatorname",
}) do
  MINIMAL_MACROS[w] = true
end

-- environments the light wrapper supports (starred variants allowed;
-- tikzpicture is deliberately absent - it always takes the full wrapper)
local MINIMAL_ENVS = {}
for _, e in ipairs({
  "equation", "align", "alignat", "flalign", "gather", "multline",
  "eqnarray", "displaymath", "math", "cases", "split", "aligned",
  "alignedat", "gathered", "subequations", "array", "matrix", "pmatrix",
  "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "smallmatrix", "cd",
  "tabular",
}) do
  MINIMAL_ENVS[e] = true
end

-- the extracted code is light-wrapper-safe: pure ASCII, only allowlisted
-- macro names and only allowlisted environments (starred forms allowed)
local function code_is_minimal_safe(code)
  if not ascii_only(code) then
    return false
  end
  for name in code:gmatch("\\(%a+)") do
    if not MINIMAL_MACROS[name] then
      return false
    end
  end
  for env in code:gmatch("\\begin%s*{([^}]+)}") do
    if not MINIMAL_ENVS[env:gsub("%*$", "")] then
      return false
    end
  end
  return true
end

-- profile for a latex/table subject: { profile, engine [, auto, why] }
-- auto=true marks a light attempt chosen by 'auto' (eligible for the single
-- full-wrapper fallback); explicit 'minimal' never falls back.
function M._latex_profile(subject)
  local mode = preamble_mode()
  if mode == "full" then
    return { profile = "full", engine = "xelatex" }
  end
  local kind = subject.kind
  if mode == "minimal" then
    local content = subject.code or subject.text or ""
    return {
      profile = "minimal",
      engine = ascii_only(content) and "pdflatex" or "xelatex",
      why = "explicit minimal",
    }
  end
  if subject.tikz then
    return { profile = "full", engine = "xelatex",
      why = "tikz needs the full wrapper (tikz.tex input chain)" }
  end
  if (gvar("preamble", nil) or "") ~= "" then
    return { profile = "full", engine = "xelatex",
      why = "custom g:mathpreview_preamble is kept verbatim" }
  end
  if kind == "table" then
    if ascii_only(subject.text or "") then
      return { profile = "minimal", engine = "pdflatex", auto = true }
    end
    return { profile = "full", engine = "xelatex",
      why = "non-ASCII table cells keep full compatibility" }
  elseif kind == "latex" then
    if code_is_minimal_safe(subject.code or "") then
      return { profile = "minimal", engine = "pdflatex", auto = true }
    end
    return { profile = "full", engine = "xelatex",
      why = "content uses macros/environments/Unicode outside the standard allowlist" }
  end
  return { profile = "full", engine = "xelatex",
    why = "subject kind " .. tostring(kind) }
end

function M._typst_document(code)
  return table.concat({
    "#set page(width: auto, height: auto, margin: 4pt)",
    "$ " .. code .. " $",
  }, "\n")
end

-- ---------------------------------------------------------------------------
-- subject detection (what is under the cursor?)
-- ---------------------------------------------------------------------------
local RASTER_EXT = { png = 1, jpg = 1, jpeg = 1, gif = 1, webp = 1, bmp = 1 }

function M.subject()
  -- 1. file path under the cursor
  local ok, path = pcall(fn.expand, "<cfile>")
  if ok and path and path ~= "" and not path:find("%c") then
    local ext = (path:match("%.(%w+)$") or ""):lower()
    if fn.filereadable(path) == 1 then
      if RASTER_EXT[ext] then
        return { kind = "raster", path = path }
      elseif ext == "svg" then
        return { kind = "svg", path = path }
      elseif ext == "pdf" then
        return { kind = "pdffile", path = path }
      elseif ext == "csv" or ext == "tsv" then
        local text = table.concat(fn.readfile(path), "\n")
        return { kind = "table", text = text, sep = (ext == "tsv") and "\t" or "," }
      end
    end
  end
  -- 2. math under the cursor
  local lines = api.nvim_buf_get_lines(0, 0, -1, false)
  local lnum, col = fn.line("."), fn.col(".")
  local ft = vim.bo.filetype
  if ft == "typst" then
    local m = M._find_delim_block(lines, lnum, col, "$")
    if m then
      return { kind = "typst", code = M._apply_combining(trim(m.code)) }
    end
  elseif ft == "python" or ft == "julia" then
    local code = M._expr_to_latex(lines[lnum] or "")
    if code then
      return { kind = "latex", code = "$" .. code .. "$" }
    end
  else
    local m = M._find_env(lines, lnum, col)
    if not m then
      m = M._find_delim_block(lines, lnum, col, "$$")
      if m then
        m.disp = true
      end
    end
    if not m then
      local inner, open = M._find_inline(lines[lnum] or "", col)
      if inner then
        m = { code = inner, disp = open == "\\[" }
      end
    end
    if m then
      local inner = M._apply_combining(trim(m.code))
      local code
      if m.env then
        code = "\\begin{" .. m.env .. "}\n" .. inner .. "\n\\end{" .. m.env .. "}"
        if INNER_MATH_ENVS[m.env:gsub("%*$", "")] then
          code = "\\[\n" .. code .. "\n\\]"
        end
      elseif m.disp then
        code = "\\[\n" .. inner .. "\n\\]"
      else
        code = "$" .. inner .. "$"
      end
      return {
        kind = "latex",
        code = code,
        tikz = (m.env == "tikzpicture") or (m.code:find("tikzpicture", 1, true) ~= nil),
      }
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- async job runner (only the latest request proceeds)
-- ---------------------------------------------------------------------------
M._seq = 0
local active_jobs = {}

local function latest()
  M._seq = M._seq + 1
  for record in pairs(active_jobs) do
    if not record.cancelled and record.handle then
      pcall(record.handle.kill, record.handle, 15)
      record.cancelled = true
    end
  end
  return M._seq
end

function M._job_count()
  local count = 0
  for _ in pairs(active_jobs) do count = count + 1 end
  return count
end

local function run(cmd, seq, cb, extra)
  local opts = { text = true, timeout = gvar("timeout", 15) * 1000 }
  if extra then
    for k, v in pairs(extra) do opts[k] = v end
  end
  local record = {}
  active_jobs[record] = true
  local ok, res = pcall(vim.system, cmd, opts, function(r)
    active_jobs[record] = nil
    -- vim.system callbacks run in a fast event context; the completion
    -- chain needs window/screen APIs → defer to the main loop
    vim.schedule(function()
      if seq == M._seq then
        cb(r)
      end
    end)
  end)
  if ok then
    record.handle = res
  else
    active_jobs[record] = nil
    cb(nil, tostring(res))
  end
end

local function res_ok(res)
  return res ~= nil and res.code == 0
end

-- ---------------------------------------------------------------------------
-- optional stage timing (profiler hook)
-- ---------------------------------------------------------------------------
-- When vim.g.mathpreview_profile is truthy, M._stage_timings collects one
-- monotonic (uv.hrtime, ns) {stage, start_ns, end_ns} entry per pipeline
-- stage (compile / gs-bbox / gs-png / composite).  Reset per preview/render;
-- nil (zero cost) otherwise.
local function profile_on()
  return vim.g.mathpreview_profile == true or vim.g.mathpreview_profile == 1
end

local function stage_begin(stage)
  if not profile_on() then
    return nil
  end
  return { stage = stage, start_ns = uv.hrtime() }
end

local function stage_end(mark)
  if mark then
    mark.end_ns = uv.hrtime()
    M._stage_timings = M._stage_timings or {}
    M._stage_timings[#M._stage_timings + 1] = mark
  end
end

-- run() with an optional profiling mark around one pipeline stage; `extra`
-- (e.g. {stdin = ...}) is forwarded to run()/vim.system
local function run_stage(stage, cmd, seq, cb, extra)
  local mark = stage_begin(stage)
  run(cmd, seq, function(res)
    stage_end(mark)
    cb(res)
  end, extra)
end

-- ---------------------------------------------------------------------------
-- tmpdir / per-render workdirs
-- ---------------------------------------------------------------------------
local tmpdir_path = nil
local function tmpdir()
  if not tmpdir_path then
    tmpdir_path = fn.tempname() .. "-mathpreview"
    fn.mkdir(tmpdir_path, "p")
  end
  M._tmpdir_path = tmpdir_path -- exposed for tests
  return tmpdir_path
end

-- Per-render workdir: rapid different-subject previews each get their own
-- out.tex/out.pdf/out.png, so a superseded compile can never clobber the
-- output of the render that is still active (they all used to share one
-- tmpdir's out.pdf/out.png).
function M._workdir(seq)
  local dir = tmpdir() .. ("/r%d"):format(seq)
  fn.mkdir(dir, "p")
  return dir
end

-- ---------------------------------------------------------------------------
-- bounded compile cache (session only)
-- ---------------------------------------------------------------------------
-- Measured motivation: re-previewing the same subject (corner<->full mode
-- changes, zoom re-renders, cursor re-entry) must rerun only ghostscript,
-- never LaTeX (~0.9-2.6 s).  Session LRU of compiled workdirs keyed by the
-- COMPILE identity (subject + profile/engine/preamble settings; never zoom,
-- frame style or placement mode - those only re-render).  Reuse re-validates
-- the -recorder out.fls INPUT dependencies (mtime sec+nsec + size): editing
-- greek.sty/tikz.tex in place does NOT change the texdir's directory mtime,
-- but the file stat changes - directory-stat-only validity would serve a
-- stale pdf.  No .fls / unparseable / missing dependency -> the entry is
-- simply not cached (conservative: recompile, never stale reuse).  Failed
-- compiles never populate the cache.  Nothing outlives nvim (VimLeavePre
-- deletes the whole tmpdir).
local compile_order = {} -- LRU order, oldest first: { key, dir, pdf, deps }
M._compile_cache = compile_order -- exposed read-only for tests/profiler

local function cache_size()
  return clamp_int(gvar("cache_size", 8), 8, 0, 64)
end

local function file_signature(path)
  local s = path and uv.fs_stat(path)
  return s and table.concat({s.size, s.mtime.sec, s.mtime.nsec or 0}, ":") or "missing"
end

-- fn.exepath costs ~150 ms per TeX engine on texlive's huge bin
-- directories, and engine_identity runs several times per preview
-- (compile_key inside render_key, plus the completion-callback re-check).
-- Memoize the resolved path per engine name: the $PATH search is the
-- expensive part.  The file signature stays live (a ~0.1 ms fs_stat) so a
-- same-path texlive upgrade still re-keys the compile cache, and a vanished
-- binary re-resolves on the next call.  Residual caveat: a swap that keeps
-- the old binary present at a different PATH position is seen only after
-- M._clear_engine_cache() (same-session PATH swaps are not a real workflow).
local exepath_cache = {} -- engine name -> resolved path ("" when not found)

local function engine_path(engine)
  local path = exepath_cache[engine]
  if path == nil or (path ~= "" and not uv.fs_stat(path)) then
    M._exepath_calls = (M._exepath_calls or 0) + 1
    path = fn.exepath(engine) or ""
    exepath_cache[engine] = path
  end
  return path
end

local function engine_identity(engine)
  local path = engine_path(engine)
  return engine .. ":" .. path .. ":" .. file_signature(path)
end
M._engine_identity = engine_identity -- test hook
M._clear_engine_cache = function()   -- test/benchmark hook
  for k in pairs(exepath_cache) do exepath_cache[k] = nil end
  M._exepath_calls = 0
end

-- compile identity of a subject.  Deliberately excludes zoom, frame style
-- and placement mode; includes the setting inputs (profile/engine/preamble/
-- mode) and the resolved engine executable identity, so a texlive upgrade
-- or a setting change re-keys the cache.
local function compile_key(subject)
  local prof = M._latex_profile(subject)
  return table.concat({
    subject.kind,
    subject.code or subject.path or subject.text or "",
    subject.sep or "",
    tostring(subject.tikz),
    gvar("preamble", nil) or "",
    prof.profile,
    prof.engine,
    engine_identity(prof.engine),
    prof.auto and engine_identity("xelatex") or "",
    preamble_mode(),
    texdir(),
  }, "\0")
end

-- INPUT files of a -recorder compile (out.fls), capped for cost; nil when
-- no dependency information is available (=> do not cache)
local function fls_deps(dir)
  local text = readfile(dir .. "/out.fls")
  if not text then
    return nil
  end
  local deps, seen = {}, {}
  local cwd = text:match("^PWD ([^\r\n]+)") or dir
  for line in text:gmatch("[^\r\n]+") do
    local path = line:match("^INPUT (.+)$")
    if path then
      path = path:match('^"(.*)"$') or path
      if path:sub(1, 1) ~= "/" then path = cwd .. "/" .. path end
      path = fn.fnamemodify(path, ":p")
      if not seen[path] then
        if #deps >= 512 then return nil end -- never cache partial dependency data
        seen[path] = true
        deps[#deps + 1] = path
      end
    end
  end
  if #deps == 0 then
    return nil
  end
  return deps
end

-- stat snapshot (mtime sec+nsec + size) of every recorded INPUT file;
-- nil when any file is unreadable (conservative: no cache entry)
local function dep_stats(paths)
  local stats = {}
  for i, p in ipairs(paths) do
    local st = uv.fs_stat(p)
    if not st then
      return nil
    end
    stats[i] = { path = p, mtime = st.mtime, size = st.size }
  end
  return stats
end

local function deps_valid(deps)
  for _, d in ipairs(deps or {}) do
    local st = uv.fs_stat(d.path)
    if not st or st.mtime.sec ~= d.mtime.sec or st.mtime.nsec ~= d.mtime.nsec
        or st.size ~= d.size then
      return false
    end
  end
  return true
end

local function cache_store(key, dir, pdf)
  if cache_size() <= 0 then
    return
  end
  local paths = fls_deps(dir)
  local stats = paths and dep_stats(paths)
  if not stats then
    return -- no/blank out.fls or unreadable dependency: never cache
  end
  for i = #compile_order, 1, -1 do
    local e = compile_order[i]
    if e.key == key then
      table.remove(compile_order, i)
    end
  end
  compile_order[#compile_order + 1] =
    { key = key, dir = dir, pdf = pdf, deps = stats }
  -- Evict entries, but retain a currently displayed PDF on disk until the
  -- new state replaces it. Never evict the just-compiled PDF before gs reads it.
  while #compile_order > cache_size() do
    local old = table.remove(compile_order, 1)
    if not (M.state and M.state.dir == old.dir) and old.dir ~= dir then
      pcall(fn.delete, old.dir, "rf")
    end
  end
end

-- cached pdf for a compile key, only when still fully valid
local function cache_lookup(key)
  if cache_size() <= 0 then
    return nil
  end
  for i = #compile_order, 1, -1 do
    local e = compile_order[i]
    if e.key == key then
      local valid = fn.filereadable(e.pdf) == 1 and deps_valid(e.deps)
      -- dependency re-validation: any mtime(nsec)/size change or a missing
      -- recorded INPUT file makes the entry stale (recompile)
      if not valid then
        table.remove(compile_order, i)
        if not (M.state and M.state.dir == e.dir) then pcall(fn.delete, e.dir, "rf") end
        return nil
      end
      table.remove(compile_order, i) -- MRU refresh
      compile_order[#compile_order + 1] = e
      return e
    end
  end
  return nil
end

-- explicit recompile hook (tests/benchmarks/profilers): drops every cached
-- compile except the live state's (its pdf backs the current placement)
function M._clear_compile_cache()
  for _, e in ipairs(compile_order) do
    if not (M.state and M.state.dir == e.dir) then
      pcall(fn.delete, e.dir, "rf")
    end
  end
  for i = #compile_order, 1, -1 do table.remove(compile_order, i) end
end

-- shared tail of every vector pipeline: fit the content png into the frame
-- budget and composite it over the rounded card.  `png` is a file whose
-- pixels are the CONTENT (no frame); card border/padding are drawn at display
-- pixel size, so they never stretch.
local function card_finish(png, w, h, seq, cb)
  local _, _, vw, vh = M._window_px()
  local cw, ch = unpack(M.cell_size())
  local aw, ah = M._content_avail(vw, vh, cw, ch)
  local scale = math.min(1, aw / w, ah / h)
  local dw, dh = math.max(1, math.floor(w * scale)), math.max(1, math.floor(h * scale))
  local content = { "(", png, "-resize", ("%dx%d!"):format(dw, dh), ")" }
  local framed = M._workdir(seq) .. "/out_framed.png"
  run_stage("composite", M._decorate_argv(content, dw, dh, framed), seq, function(res)
    local d, W, H
    if res_ok(res) then
      d, W, H = read_decorated(framed)
    end
    if d then
      cb(d, W, H)
      return
    end
    -- decoration failed: fall back to the undecorated content
    local data = readfile(png)
    if data then
      cb(data, w, h)
    else
      cb(nil, "composite produced no png")
    end
  end)
end

-- ---------------------------------------------------------------------------
-- web rendering path: node + MathJax → standalone SVG → rsvg-convert
-- ---------------------------------------------------------------------------
-- Measured motivation: a full TeX compile costs ~1.0-3.0 s per equation; the
-- MathJax path (node, one shot) renders in ~0.4 s and rsvg rasterization +
-- the card composite add ~50 ms.  MathJax is an APPROXIMATION of LaTeX: no
-- \usepackage, no tikz, no personal macros (greek.sty), so it will not work
-- for every subject.  g:mathpreview_engine selects the path:
--   "web"  always web for LaTeX subjects (no TeX fallback)
--   "tex"  always the real TeX pipeline (previous behavior, untouched)
--   "auto" (default) web first; on ANY loud web failure (missing node,
--          missing mathjax-full, parse error, no output) fall back ONCE to
--          the TeX pipeline.  Web success → no TeX involved at all.
-- Only plain LaTeX subjects use web (tables and tikz go straight to TeX;
-- typst/raster/svg/pdffile are unaffected).  The LaTeX preamble settings do
-- NOT apply to the web path; the SVG is cached per render key (zoom-
-- independent: it is vector and re-rasterized at any size), so zoom
-- re-renders rerun only rsvg + composite — never node.
local web_order = {} -- LRU order, oldest first: { key, dir, svg }

-- resolve the renderer script next to this module (…/vim/lua → …/vim/web)
local web_script
do
  local src = (debug and debug.getinfo) and debug.getinfo(1, "S").source or ""
  local here = src:sub(1, 1) == "@" and src:sub(2) or src
  web_script = fn.fnamemodify(here, ":h") .. "/../web/mathweb.js"
end

-- engine mode: "auto" | "web" | "tex" (invalid → warn once, behave as auto)
local engine_warned = false
local function engine_mode()
  local v = gvar("engine", "auto")
  if v == "web" or v == "tex" then
    return v
  end
  if v ~= "auto" and not engine_warned then
    engine_warned = true
    notify(("invalid g:mathpreview_engine %s (use auto|web|tex): using auto")
      :format(tostring(v)))
  end
  return "auto"
end
M._engine_mode = engine_mode -- test hook

-- web identity: node binary + renderer script + mathjax-full presence.  A
-- changed script or library re-keys the web cache (like engine_identity does
-- for TeX engines).  nil when node or the script is unusable.
local function web_identity()
  local node = engine_path("node")
  if node == "" then
    return nil
  end
  local sig = web_script and file_signature(web_script) or "missing"
  local lib = uv.fs_stat(web_script and (fn.fnamemodify(web_script, ":h")
    .. "/node_modules/mathjax-full/package.json") or "")
  return table.concat({ node, web_script, sig,
    lib and table.concat({ lib.size, lib.mtime.sec }, ":") or "missing" }, ":")
end
M._web_identity = web_identity -- test hook

-- strip the outer math delimiters the subject carries ($...$ / \[...\]) and
-- report whether the content is display math; MathJax takes bare TeX plus a
-- display flag, a literal leading $ would be parsed as a macro escape
local function web_tex(subject)
  local tex = subject.code or ""
  local disp = true
  if tex:sub(1, 1) == "$" and tex:sub(-1) == "$" and #tex >= 2 then
    tex, disp = tex:sub(2, -2), false
  end
  tex = tex:gsub("^\\%[%s*", ""):gsub("%s*\\%]$", "")
  return tex, disp
end
M._web_tex = web_tex -- test hook

-- compile identity of a web subject (zoom-independent: the SVG is vector)
local function web_key(subject)
  local ident = web_identity()
  if not ident then
    return nil
  end
  local tex, disp = web_tex(subject)
  return table.concat({ "web", tex, ident, tostring(disp) }, "\0")
end

local function web_store(key, dir, svg, w, h)
  if cache_size() <= 0 then
    return
  end
  for i = #web_order, 1, -1 do
    if web_order[i].key == key then
      table.remove(web_order, i)
    end
  end
  -- w/h are the SVG's px dimensions at the reference em (100): they scale to
  -- any display size because the SVG is vector
  web_order[#web_order + 1] = { key = key, dir = dir, svg = svg, w = w, h = h }
  while #web_order > cache_size() do
    local old = table.remove(web_order, 1)
    if not (M.state and M.state.dir == old.dir) and old.dir ~= dir then
      pcall(fn.delete, old.dir, "rf")
    end
  end
end

-- cached svg for a web key; only when the file still exists
local function web_lookup(key)
  if cache_size() <= 0 or not key then
    return nil
  end
  for i = #web_order, 1, -1 do
    local e = web_order[i]
    if e.key == key then
      if fn.filereadable(e.svg) == 1 then
        table.remove(web_order, i) -- MRU refresh
        web_order[#web_order + 1] = e
        return e, e.w, e.h
      end
      table.remove(web_order, i)
      if not (M.state and M.state.dir == e.dir) then
        pcall(fn.delete, e.dir, "rf")
      end
      return nil
    end
  end
  return nil
end

function M._clear_web_cache()
  for _, e in ipairs(web_order) do
    if not (M.state and M.state.dir == e.dir) then
      pcall(fn.delete, e.dir, "rf")
    end
  end
  for i = #web_order, 1, -1 do table.remove(web_order, i) end
end

-- rasterize the cached SVG at content pixel size (w, h) and composite the
-- card; em_px = cell height * zoom matches the TeX pipeline (12 pt em drawn
-- one cell tall) — a full mode additionally upscales to fill the viewport
-- budget (TeX's density-fitting equivalent)
local function web_rasterize(svg, w0, h0, mode, seq, cb)
  local _, _, vw, vh = M._window_px()
  local cw, chh = unpack(M.cell_size())
  local aw, ah = M._content_avail(vw, vh, cw, chh)
  local w, h = w0, h0
  if mode == "full" then
    local s = M._fit_scale(w0, h0, 1, aw, ah)
    w, h = math.max(1, math.floor(w0 * s + 0.5)), math.max(1, math.floor(h0 * s + 0.5))
  end
  local png = M._workdir(seq) .. "/web.png"
  run_stage("rsvg", { "rsvg-convert", "-w", tostring(w), "-h", tostring(h),
    "-o", png, svg }, seq, function(res)
    if not res_ok(res) or fn.filereadable(png) ~= 1 then
      cb(nil, "rsvg-convert failed")
      return
    end
    card_finish(png, w, h, seq, cb)
  end)
end

-- render a LaTeX subject through the web path; cb(nil, msg, {loud=true}) on
-- failure so the caller can decide the tex fallback (auto) or the bug icon
-- (engine = "web")
local function render_web(subject, mode, seq, cb)  local key = web_key(subject)
  if not key then
    cb(nil, "web renderer unavailable (node or web/mathweb.js missing)",
      { loud = true })
    return
  end
  local cached, cw0, ch0 = web_lookup(key)
  if cached then
    local em = select(2, unpack(M.cell_size())) * cur_zoom()
    local w0 = math.max(1, math.floor((cw0 or cached.w) * em / 100 + 0.5))
    local h0 = math.max(1, math.floor((ch0 or cached.h) * em / 100 + 0.5))
    web_rasterize(cached.svg, w0, h0, mode, seq, function(png, w, h)
      if png then
        cb(png, w, h, { dir = cached.dir, svg = cached.svg, web = true })
      else
        cb(nil, w, { loud = true })
      end
    end)
    return
  end
  local dir = M._workdir(seq)
  local svg = dir .. "/out.svg"
  local em = select(2, unpack(M.cell_size())) * cur_zoom()
  local tex, disp = web_tex(subject)
  local req = vim.fn.json_encode({
    tex = tex,
    display = disp,
    em = 100, -- reference em: cached SVG is zoom-independent, rsvg resizes
    out = svg,
  })
  run_stage("web-render", { engine_path("node"), web_script }, seq, function(res)
    local ok, out = pcall(fn.json_decode, res and res.stdout or "")
    if res_ok(res) and ok and type(out) == "table" and out.ok and out.w > 0
        and fn.filereadable(svg) == 1 then
      web_store(key, dir, svg, out.w, out.h)
      -- the SVG was written at the reference em (100 px/em): the display size
      -- scales it to em_px = cell height * zoom, TeX's 12 pt convention
      local w0 = math.max(1, math.floor(out.w * em / 100 + 0.5))
      local h0 = math.max(1, math.floor(out.h * em / 100 + 0.5))
      web_rasterize(svg, w0, h0, mode, seq, function(png, w, h)
        if png then
          cb(png, w, h, { dir = dir, svg = svg, web = true })
        else
          cb(nil, w, { loud = true })
        end
      end)
      return
    end
    local why = (ok and type(out) == "table" and not out.ok and out.error)
      or (res and ("exit code " .. tostring(res.code))) or "spawn failed"
    if res and res.code == 124 then why = "timed out" end
    cb(nil, "web render failed (" .. why .. ")", { loud = true })
  end, { stdin = req .. "\n" })
end
M._render_web = render_web -- test hook

-- drop workdirs of finished/superseded renders, but never the one holding
-- the cached pdf of the live state (zoom re-renders re-read that pdf)
function M._clean_workdirs(keep)
  local root = tmpdir()
  local retained = {}
  if keep then retained[keep] = true end
  if M.state and M.state.dir then retained[M.state.dir] = true end
  for _, entry in ipairs(compile_order) do retained[entry.dir] = true end
  for _, entry in ipairs(web_order) do retained[entry.dir] = true end
  local scandir = uv.fs_scandir(root)
  if not scandir then
    return
  end
  while true do
    local name = uv.fs_scandir_next(scandir)
    if not name then
      break
    end
    if name:match("^r%d+$") and not retained[root .. "/" .. name] then
      pcall(fn.delete, root .. "/" .. name, "rf")
    end
  end
end

-- Render identity includes display settings and current dependency versions;
-- the PDF compile key deliberately does not include display-only settings.
local function render_key(subject)
  local parts = {
    subject.kind, subject.code or subject.path or subject.text or "",
    subject.sep or "", tostring(cur_zoom()), tostring(bg_alpha()),
    tostring(raster_scale()), tostring(margin_cells()),
    tostring(select(1, frame_style())), tostring(select(2, frame_style())),
    tostring(gvar("border_radius", 8)), frame_color(),
  }
  if subject.kind == "latex" or subject.kind == "table" then
    local key = compile_key(subject)
    parts[#parts + 1] = key
    -- the renderer switch selects between the web and TeX pipelines for
    -- plain latex subjects; switching must produce a fresh render state
    parts[#parts + 1] = (subject.kind == "latex" and not subject.tikz)
      and engine_mode() or "tex"
    local deps = M.state and M.state.compile_identity == key and M.state.deps
    if not deps then
      for _, entry in ipairs(compile_order) do
        if entry.key == key then deps = entry.deps; break end
      end
    end
    for _, dep in ipairs(deps or {}) do
      parts[#parts + 1] = dep.path .. ":" .. file_signature(dep.path)
    end
  elseif subject.path then
    parts[#parts + 1] = file_signature(subject.path)
  end
  return fn.sha256(table.concat(parts, "\0"))
end

-- ---------------------------------------------------------------------------
-- render pipeline
-- ---------------------------------------------------------------------------
-- pdf → [bbox for full mode] → gs -sDEVICE=pngalpha at the density that
-- matches the display size → ONE convert pass compositing the content over
-- the rounded frame card (semi-white body + muted border) → png.
-- Runs on the *cached* pdf for zoom changes, so re-renders skip LaTeX.
local function pdf_to_png(pdf, mode, seq, cb)
  local dir = M._workdir(seq)
  local png = dir .. "/out.png"

  -- draw the card at display dimensions and composite the content into it
  -- (one pass: body fill at bg_alpha, border stroke, rounded clipping)
  local function finish(w, h)
    card_finish(png, w, h, seq, cb)
  end

  local function to_png(density, refit)
    density = math.min(math.max(density, 36), 2400)
    run_stage("gs-png", {
      "gs", "-dBATCH", "-dNOPAUSE", "-dSAFER", "-sDEVICE=pngalpha",
      "-r" .. string.format("%.2f", density),
      "-dTextAlphaBits=4", "-dGraphicsAlphaBits=4",
      "-sOutputFile=" .. png, pdf,
    }, seq, function(res)
      if not res_ok(res) then
        cb(nil, "ghostscript failed (code " .. tostring(res and res.code) .. ")")
        return
      end
      local data = readfile(png)
      local w, h
      if data then w, h = png_dims(data) end
      if not w then
        cb(nil, "gs produced an invalid png")
        return
      end
      if refit and mode == "full" then
        -- gs may round the size slightly beyond the window: render once
        -- more at a lower density so fullscreen really fits
        local _, _, vw, vh = M._window_px()
        local cw, chh = unpack(M.cell_size())
        local availw, availh = M._content_avail(vw, vh, cw, chh)
        if w > availw or h > availh then
          to_png(density * math.min(availw / w, availh / h), false)
          return
        end
      end
      finish(w, h)
    end)
  end

  local ppp = px_per_pt()
  if mode == "full" then
    run_stage("gs-bbox", { "gs", "-dBATCH", "-dNOPAUSE", "-sDEVICE=bbox", pdf }, seq, function(res)
      local out = res and ((res.stdout or "") .. (res.stderr or "")) or ""
      local x0, y0, x1, y1 = out:match("HiResBoundingBox:%s*(%-?[%.%d]+)%s+(%-?[%.%d]+)%s+(%-?[%.%d]+)%s+(%-?[%.%d]+)")
      local density
      if x0 then
        local wpt = tonumber(x1) - tonumber(x0) + 2
        local hpt = tonumber(y1) - tonumber(y0) + 2
        local _, _, vw, vh = M._window_px()
        local cw, chh = unpack(M.cell_size())
        local availw, availh = M._content_avail(vw, vh, cw, chh)
        density = 72 * ppp * M._fit_scale(wpt, hpt, ppp, availw, availh)
      else
        -- bbox failed: fall back to natural size
        density = 72 * ppp
      end
      to_png(density, true)
    end)
  else
    to_png(72 * ppp * cur_zoom(), false)
  end
end

-- the real TeX pipeline for latex/table subjects (compile identity → cache →
-- pdfLaTeX/XeLaTeX wrapper → pdf): untouched by the web path except that the
-- web dispatcher below may call it as the auto-mode fallback
local function render_tex(subject, mode, seq, cb)
  local dir = M._workdir(seq)
  local pdf = dir .. "/out.pdf"
  local key = compile_key(subject)
  local cached = cache_lookup(key)
  if cached then
    pdf_to_png(cached.pdf, mode, seq, function(data, w, h)
      cb(data, w, h, { pdf = cached.pdf, dir = cached.dir })
    end)
    return
  end
  local function recoverable(log)
    for _, signature in ipairs({
      "Missing $ inserted", "Misplaced alignment tab", "Extra alignment tab",
      "Runaway argument", "Paragraph ended before", "Missing } inserted",
      "Missing { inserted", "Double subscript", "Double superscript",
    }) do
      if log:find(signature, 1, true) then return false end
    end
    return true -- unknown failures get one compatibility attempt, not a loop
  end
  local function attempt(profile, may_retry)
    for _, name in ipairs({ "out.pdf", "out.png", "out.log", "out.fls", "out.aux" }) do
      os.remove(dir .. "/" .. name)
    end
    local doc
    if subject.kind == "table" then
      doc = M._table_document(subject.text, subject.sep)
    else
      doc = M._latex_document(subject.code, {tikz = subject.tikz, profile = profile.profile})
    end
    if not doc then cb(nil, "empty table"); return end
    local tex = dir .. "/out.tex"
    local f = io.open(tex, "w")
    if not f then cb(nil, "cannot write LaTeX preview source"); return end
    f:write(doc)
    f:close()
    local cmd = {
      "env", "TEXINPUTS=" .. texdir() .. ":", profile.engine,
      "-interaction=nonstopmode", "-halt-on-error", "-recorder",
      "-output-directory=" .. dir, tex,
    }
    run_stage("compile", cmd, seq, function(res)
      if res_ok(res) and fn.filereadable(pdf) == 1 then
        cache_store(key, dir, pdf)
        pdf_to_png(pdf, mode, seq, function(data, w, h)
          cb(data, w, h, { pdf = pdf, dir = dir })
        end)
        return
      end
      if may_retry and (not res or res.code ~= 124)
          and recoverable(readfile(dir .. "/out.log") or "") then
        attempt({ profile = "full", engine = "xelatex" }, false)
        return
      end
      local why = res and ("exit code " .. tostring(res.code)) or "spawn failed"
      if res and res.code == 124 then why = "timed out" end
      cb(nil, "compile failed (" .. why .. "), log: " .. dir .. "/out.log")
    end)
  end
  local profile = M._latex_profile(subject)
  attempt(profile, profile.auto == true)
end

-- vector: pdffile/typst keep their own pipelines; latex/table subjects may
-- take the fast web path (node + MathJax → SVG → rsvg-convert) depending on
-- g:mathpreview_engine.  In "auto" a tex-cache hit is used first (an existing
-- pdf re-renders faster than web renders) and otherwise web is tried before
-- TeX, falling back to the full TeX pipeline on loud web failures.  In "web"
-- mode the tex cache is ignored (explicitly requested renderer); in "tex"
-- mode this behaves exactly as before the web path existed.
local function render_vector(subject, mode, seq, cb)
  local dir = M._workdir(seq)
  local pdf = dir .. "/out.pdf"
  if subject.kind == "pdffile" then
    local src = subject.path
    pdf_to_png(src, mode, seq, function(data, w, h)
      cb(data, w, h, { pdf = src })
    end)
    return
  end
  if subject.kind == "typst" then
    local typ = dir .. "/out.typ"
    local f = io.open(typ, "w")
    if not f then cb(nil, "cannot write Typst preview source"); return end
    f:write(M._typst_document(subject.code))
    f:close()
    os.remove(pdf)
    run_stage("compile", { "typst", "compile", "--format", "pdf", typ, pdf }, seq, function(res)
      if not res_ok(res) or fn.filereadable(pdf) ~= 1 then
        cb(nil, "Typst compile failed"); return
      end
      pdf_to_png(pdf, mode, seq, function(data, w, h)
        cb(data, w, h, { pdf = pdf, dir = dir })
      end)
    end)
    return
  end
  if subject.kind ~= "latex" and subject.kind ~= "table" then
    cb(nil, "unknown subject kind " .. tostring(subject.kind))
    return
  end
  -- web eligibility: plain LaTeX only — tables use tabular and tikz pictures
  -- are TeX-native, MathJax supports neither
  local emode = (subject.kind == "latex" and not subject.tikz)
    and engine_mode() or "tex"
  if emode == "tex" then
    render_tex(subject, mode, seq, cb)
    return
  end
  if emode == "auto" then
    local key = compile_key(subject)
    local cached = cache_lookup(key)
    if cached then
      pdf_to_png(cached.pdf, mode, seq, function(data, w, h)
        cb(data, w, h, { pdf = cached.pdf, dir = cached.dir })
      end)
      return
    end
  end
  render_web(subject, mode, seq, function(png, w, h, info)
    if png then
      cb(png, w, h, info)
      return
    end
    if emode == "auto" then
      -- loud web failure → exactly one real-TeX attempt (never a loop)
      render_tex(subject, mode, seq, cb)
    else
      cb(nil, w) -- engine = "web": loud failure → bug icon + hint
    end
  end)
end

-- raster / svg: dimensions → display size (raster_scale × zoom, clamped to
-- the content budget of the active viewport) → ONE convert pass that scales
-- the source to the display size and composites it over the frame card.
-- The card is drawn at display pixel size, so border/padding never get
-- stretched by the image scale (no kitty c=/r= scaling of a framed png).
-- displayed content footprint in display pixels
function M._raster_display(w, h, mode)
  local _, _, vw, vh = M._window_px()
  local cw, chh = unpack(M.cell_size())
  local availw, availh = M._content_avail(vw, vh, cw, chh)
  local scale
  if mode == "full" then
    scale = math.min(availw / w, availh / h)
  else
    scale = raster_scale() * cur_zoom()
    if w * scale > availw or h * scale > availh then
      scale = math.min(availw / w, availh / h)
    end
  end
  local dw = math.min(availw, math.max(1, math.floor(w * scale + 0.5)))
  local dh = math.min(availh, math.max(1, math.floor(h * scale + 0.5)))
  return dw, dh
end

local function render_raster(subject, mode, seq, cb)
  local path = subject.path

  -- the framed png at display size: scale the source to the content size
  -- (aspect preserved by construction of dw/dh) and composite the card in
  -- the same convert pass
  local function dims_known(w, h)
    if not w or not h or w <= 0 or h <= 0 then
      cb(nil, "cannot determine image size")
      return
    end
    local dw, dh = M._raster_display(w, h, mode)
    local framed = M._workdir(seq) .. "/framed.png"
    run(M._decorate_argv(
      { "(", path, "-resize", ("%dx%d!"):format(dw, dh), ")" },
      dw, dh, framed), seq, function(res)
      local d, W, H
      if res_ok(res) then
        d, W, H = read_decorated(framed)
      end
      if not d then
        cb(nil, "convert failed")
        return
      end
      cb(d, W, H, { dw = W, dh = H, nw = w, nh = h })
    end)
  end

  if subject.kind == "svg" then
    -- render at the target display width: crisp vector scaling, then the
    -- same frame pass over the rendered png
    local svgpng = M._workdir(seq) .. "/svg.png"
    run({ "identify", "-format", "%w %h", path }, seq, function(res)
      local w, h
      if res and res.stdout then
        w, h = res.stdout:match("(%d+)%s+(%d+)")
      end
      w, h = tonumber(w), tonumber(h)
      if not w or not h or w <= 0 or h <= 0 then
        cb(nil, "cannot determine image size")
        return
      end
      local dw, dh = M._raster_display(w, h, mode)
      run({ "rsvg-convert", "--keep-aspect-ratio", "-w", tostring(dw),
        "-o", svgpng, path }, seq, function(res2)
        if not res_ok(res2) then
          cb(nil, "rsvg-convert failed")
          return
        end
        local data = readfile(svgpng)
        local pw, ph
        if data then
          pw, ph = png_dims(data)
        end
        if not data or not pw then
          cb(nil, "rsvg-convert produced no png")
          return
        end
        -- frame the rendered svg png (already at display size)
        local framed = M._workdir(seq) .. "/framed.png"
        run(M._decorate_argv({ "(", svgpng, ")" }, pw, ph, framed), seq,
          function(res3)
            local d, W, H
            if res_ok(res3) then
              d, W, H = read_decorated(framed)
            end
            if not d then
              cb(nil, "convert failed")
              return
            end
            cb(d, W, H, { dw = W, dh = H, nw = w, nh = h })
          end)
      end)
    end)
    return
  end

  -- dimensions: PNG IHDR, else ImageMagick identify
  local data = readfile(path)
  if data then
    local w, h = png_dims(data)
    if w then
      dims_known(w, h)
      return
    end
  end
  run({ "identify", "-format", "%w %h", path }, seq, function(res)
    local w, h
    if res and res.stdout then
      w, h = res.stdout:match("(%d+)%s+(%d+)")
    end
    if not w then
      cb(nil, "cannot determine image size")
      return
    end
    dims_known(tonumber(w), tonumber(h))
  end)
end

local function render(subject, mode, seq, cb)
  if subject.kind == "raster" or subject.kind == "svg" then
    render_raster(subject, mode, seq, cb)
  else
    render_vector(subject, mode, seq, cb)
  end
end

-- ---------------------------------------------------------------------------
-- instant icons: hourglass placeholder + failure bug, drawn with ImageMagick
-- only (no LaTeX), generated once so they are ready before any render
-- ---------------------------------------------------------------------------
local icons = nil

local ICON_HOURGLASS = {
  "-size", "44x44", "xc:none",
  "-fill", "#c8a020", "-stroke", "#6a5210", "-strokewidth", "2",
  "-draw", "line 8,6 36,6", "-draw", "line 8,38 36,38",
  "-draw", "polygon 10,8 34,8 22,23", "-draw", "polygon 10,36 34,36 22,23",
  "-draw", "circle 22,34 22,33",
}
local ICON_BUG = {
  "-size", "44x44", "xc:none",
  "-fill", "#c04040", "-stroke", "#5a1a1a", "-strokewidth", "2",
  "-draw", "ellipse 22,26 10,13 0,360", "-draw", "ellipse 22,14 5,6 0,360",
  "-draw", "line 12,18 3,10", "-draw", "line 32,18 41,10",
  "-draw", "line 13,22 3,20", "-draw", "line 31,22 41,20",
  "-draw", "line 13,32 4,36", "-draw", "line 31,32 40,36",
}
-- idle Σ: dim gray chevron between two bars, shown when the cursor leaves
-- a subject (so the previous preview does not linger forever)
local ICON_SIGMA = {
  "-size", "44x44", "xc:none",
  "-fill", "none", "-stroke", "#8a92a0", "-strokewidth", "3",
  "-draw", "polyline 12,8 34,8 14,22 34,36 12,36",
}

-- icon ids are fixed offsets inside the preview's session-unique id range
-- (hourglass, bug, sigma; error hints get fresh real-image ids per failure)
local function icon_def(id, args)
  local path = tmpdir() .. ("/icon%d.png"):format(id)
  -- the icon canvas (44x44) is framed by the shared card in the SAME
  -- convert pass: generated once at setup, reused from the terminal cache
  local argv = M._decorate_argv(args, 44, 44, path)
  local ok = pcall(vim.fn.system, argv)
  if not ok or vim.v.shell_error ~= 0 then
    return nil
  end
  local data = readfile(path)
  local w, h
      if data then w, h = png_dims(data) end
  if not data or not w then
    return nil
  end
  return { id = id, png = data, w = w, h = h, shown = false }
end

local icon_style
function M._gen_icons()
  local padding, border = frame_style()
  local style = table.concat({padding, border, frame_radius(512, 512),
    frame_color(), bg_alpha()}, ":")
  if icons and icon_style == style then
    return
  end
  if icons then
    for _, icon in pairs(icons) do
      if M._owned[icon.id] then
        M._emit(delete_image_seq(icon.id))
        M._owned[icon.id] = nil
        if M._placed and M._placed.id == icon.id then M._placed = nil end
      end
    end
  end
  icon_style = style
  icons = {
    hour = icon_def(id_base() + 1, ICON_HOURGLASS),
    bug = icon_def(id_base() + 2, ICON_BUG),
    sigma = icon_def(id_base() + 4, ICON_SIGMA),
  }
  M._icons = icons -- test hook
end
M._icons_reset = function() icons = nil end -- test hook

-- mark all icon data as gone from the terminal: only called when the icon
-- images were actually freed (teardown), so the next show retransmits them
reset_icon_flags = function()
  if icons then
    for _, k in ipairs({ "hour", "bug", "sigma" }) do
      if icons[k] then
        icons[k].shown = false
      end
    end
  end
end

-- ---------------------------------------------------------------------------
-- display
-- ---------------------------------------------------------------------------
M.state = nil
M._pending = nil -- { key =, mode =, seq = } of a compile currently in flight
M._corner = 0 -- session-global corner index: 0 UR, 1 LR, 2 LL, 3 UL

-- dedupe key for the state after a re-render (subject + current zoom)
local function state_key(st)
  return render_key(st.subject)
end

-- where a framed canvas of dw×dh px goes for the given mode.  Full mode is
-- ALWAYS centered in the active buffer's text viewport (raster, vector,
-- icons alike); corner mode keeps the four-corner cycle.
local function placement_pos(mode, dw, dh)
  local wx, wy, vw, vh = M._window_px()
  if mode == "full" then
    return M._center_in(wx, wy, vw, vh, dw, dh)
  end
  local cw, chh = unpack(M.cell_size())
  return M._corner_pos(M._corner, dw, dh,
    { x = wx, y = wy, w = vw, h = vh }, cw, chh)
end

-- re-place the current image (same id; the data must still be owned —
-- freed data is never re-placed)
local function place_state()
  if not M.state then
    return
  end
  local st = M.state
  if not M._owned[st.id] then
    return
  end
  local x, y = placement_pos(st.mode, st.dw, st.dh)
  transition(st.id, nil, x, y, st.cols, st.rows, "real", nil)
end

-- show an instant icon (hourglass / bug / error hint / sigma) where the
-- image will appear; one atomic write that leaves exactly one image visible
local function show_icon(icon, mode, seq, opts)
  opts = opts or {}
  if seq ~= M._seq then
    return
  end
  if not icon then
    -- nothing available: at least drop the current placement so no stale
    -- image keeps showing (data stays cached for later re-shows)
    if M._placed then
      M._emit(delete_placement_seq(M._placed.id, false))
      M._placed = nil
    end
    M._visible = false
    return
  end
  local x, y = placement_pos(mode, icon.w, icon.h)
  -- retransmit only when the data is not cached in the terminal (never
  -- shown before, or freed by a teardown since)
  local png = nil
  if opts.force_transmit or not icon.shown or not M._owned[icon.id] then
    icon.shown = true
    png = icon.png
  end
  transition(icon.id, png, x, y, nil, nil, icon.kind or "icon", nil)
  sweep_orphans()
end

-- first meaningful LaTeX error from out.log: the "! ..." line plus the
-- following l.<n> context line
function M._extract_log_error(logpath)
  local f = io.open(logpath, "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  local lines = {}
  for l in (text or ""):gmatch("[^\r\n]+") do
    lines[#lines + 1] = l
  end
  for i, l in ipairs(lines) do
    if l:sub(1, 2) == "! " then
      local out = { trim(l) }
      local nl = lines[i + 1]
      if nl and nl:match("^l%.%d+") then
        out[#out + 1] = trim(nl)
      end
      return out
    end
  end
  return nil
end

-- greedy wrap at ~60 columns
local function wrap60(s, width)
  width = width or 60
  local out, line = {}, ""
  for word in s:gmatch("%S+") do
    if line ~= "" and #line + 1 + #word > width then
      out[#out + 1] = line
      line = word
    elseif line == "" then
      line = word
    else
      line = line .. " " .. word
    end
  end
  out[#out + 1] = line
  return table.concat(out, "\n")
end

-- short "LaTeX: ..." hint image via convert label: (fast, no LaTeX), then
-- the same frame card as every other subject
local function error_hint_image(err_lines, dir, seq, cb)
  local path = (dir or tmpdir()) .. "/errhint.png"
  local parts = {}
  for i, l in ipairs(err_lines) do
    if i == 1 then
      l = l:gsub("%.$", "")
    end
    l = (l:gsub("%c", " ")):gsub("%s+", " ")
    parts[#parts + 1] = wrap60(l, 60)
  end
  local text = "LaTeX: " .. table.concat(parts, "\n")
  local ok = pcall(vim.fn.system, {
    "convert", "-background", "white", "-fill", "black", "-pointsize", "16",
    "label:" .. text, path,
  })
  if not ok or vim.v.shell_error ~= 0 then
    cb(nil)
    return
  end
  local data, w, h = read_decorated(path)
  if not data then
    cb(nil)
    return
  end
  -- frame the hint in the same card as real content (async: one convert)
  local framed = (dir or tmpdir()) .. "/errhint_framed.png"
  run(M._decorate_argv({ "(", path, ")" }, w, h, framed), seq, function(res)
    local d, W, H
    if res_ok(res) then
      d, W, H = read_decorated(framed)
    end
    if not d then
      -- fall back to the undecorated hint
      d, W, H = data, w, h
    end
    -- regenerated per failure under a fresh id: always retransmitted (the
    -- previous hint's data is freed by the orphan sweep once unplaced)
    cb({ id = next_real_id(), png = d, w = W, h = H, shown = true, kind = "real" })
  end)
end

local function on_render_failure(msg, opts, seq, mode)
  mode = mode or (M.state and M.state.mode) or "corner"
  local dir = M._workdir(seq)
  M._gen_icons()
  -- replace the hourglass with the bug icon at the same position
  show_icon(icons.bug, mode, seq)
  -- then try a short error-hint image from the LaTeX log
  local errs = M._extract_log_error(dir .. "/out.log")
  if errs then
    error_hint_image(errs, dir, seq, function(hint)
      if seq ~= M._seq then
        return -- superseded meanwhile: never resurrect
      end
      if hint then
        show_icon(hint, mode, seq, { force_transmit = true })
      end
    end)
  end
  -- the failed render owns the display now (no stale state left behind)
  M.state = nil
  -- free content data that is now neither placed nor referenced by state
  sweep_orphans()
  if not opts.silent then
    notify(msg or "render failed", vim.log.levels.ERROR)
  end
end

-- ---------------------------------------------------------------------------
-- idle Σ state: on leaving a subject the image is swapped for the Σ icon
-- immediately; after g:mathpreview_idle_timeout seconds (0 = never) without
-- a new preview the image is removed entirely
-- ---------------------------------------------------------------------------
M._idle = false    -- Σ is currently displayed
M._visible = false -- something is placed on the terminal right now

local idle_timer = nil

local function idle_timeout_ms()
  local t = tonumber(gvar("idle_timeout", 5)) or 0
  return math.max(0, t) * 1000
end

-- stop a pending teardown timer only (does not touch the idle state)
local function cancel_timer()
  if idle_timer then
    local t = idle_timer
    idle_timer = nil
    pcall(function()
      t:stop()
      t:close()
    end)
  end
end

local function cancel_idle()
  cancel_timer()
  M._idle = false
end

-- delayed teardown: only runs when nothing re-entered the idle path
local function arm_idle()
  local ms = idle_timeout_ms()
  if ms <= 0 then
    return -- Σ stays until something else happens
  end
  cancel_timer()
  idle_timer = uv.new_timer()
  idle_timer:start(ms, 0, vim.schedule_wrap(function()
    cancel_timer()
    if not M._idle then
      return -- cancelled meanwhile
    end
    M._idle = false
    latest() -- invalidate and stop any in-flight render
    M._pending = nil
    M.state = nil
    teardown_owned()
  end))
end

-- the cursor left the subject: swap whatever is displayed for the Σ icon
-- (instant, pre-generated) and arm the delayed removal
local function leave_subject()
  if M._idle or not M._visible then
    return
  end
  M._idle = true
  latest() -- an in-flight render belongs to the left subject
  M._pending = nil
  M._gen_icons()
  show_icon(icons.sigma, (M.state and M.state.mode) or "corner", M._seq)
  arm_idle()
end

-- render completion: replace whatever is on screen with the new content
-- image. The superseded content image's data is freed in the same ordered
-- write (free_id); icon data stays cached.
local function emit_image(png, id, x, y, cols, rows, free_id)
  transition(id, png, x, y, cols, rows, "real", free_id)
  sweep_orphans()
end

-- preview the subject under the cursor
function M.preview(opts)
  opts = opts or {}
  if vim.bo.buftype ~= "" then
    return
  end
  local mode = opts.mode or "corner"
  local subject = M.subject()
  if not subject then
    if not opts.silent then
      notify("nothing to preview under the cursor")
    end
    return
  end
  -- a preview is about to happen: Σ teardown cancelled, image returns
  cancel_idle()
  local key = render_key(subject)
  local window = { M._window_px() }
  -- same subject + same mode: don't recompile, just move the placement
  if not opts.force and M.state and M.state.key == key and M.state.mode == mode
      and M.state.win[3] == window[3] and M.state.win[4] == window[4] then
    if M._pending then latest(); M._pending = nil end
    M.state.win = window
    place_state()
    M._clean_workdirs(M.state.dir)
    return
  end
  -- a compile for this exact subject/mode is already in flight: never spawn
  -- a second one (CursorMoved fires per keystroke while nothing is done yet)
  if not opts.force and M._pending and M._pending.key == key
      and M._pending.mode == mode then
    return
  end
  local seq = latest()
  M._stage_timings = profile_on() and {} or nil
  M._pending = { key = key, mode = mode, seq = seq }
  -- instant placeholder at the position the real image will take
  M._gen_icons()
  show_icon(icons.hour, mode, seq)
  -- render callback convention: success → cb(png, w, h [, info]);
  -- failure → cb(nil, msg)
  render(subject, mode, seq, function(png, w, h, info)
    if seq ~= M._seq then
      return -- superseded (new preview / clear / idle): never resurrect
    end
    if M._pending and M._pending.seq == seq then
      M._pending = nil
    end
    if not png then
      on_render_failure(w, opts, seq, mode)
      return
    end
    local prev_id = M.state and M.state.id or nil
    local st = {
      id = next_real_id(),
      w = w, h = h,
      dw = (info and info.dw) or w,
      dh = (info and info.dh) or h,
      cols = info and info.cols or nil,
      rows = info and info.rows or nil,
      nw = (info and info.nw) or w,
      nh = (info and info.nh) or h,
      mode = mode, win = { M._window_px() },
      pdf = info and info.pdf or nil,
      svg = info and info.svg or nil,
      web = info and info.web or nil,
      dir = info and info.dir or nil,
      subject = subject, kind = subject.kind,
      compile_identity = (subject.kind == "latex" or subject.kind == "table")
        and compile_key(subject) or nil,
    }
    if info and info.dir then
      local paths = fls_deps(info.dir)
      st.deps = paths and dep_stats(paths) or nil
    end
    M.state = st
    st.key = render_key(subject)
    local x, y = placement_pos(mode, st.dw, st.dh)
    emit_image(png, st.id, x, y, st.cols, st.rows, prev_id)
    M._clean_workdirs(st.dir)
    if not opts.silent then
      vim.cmd("redraw")
    end
  end)
end

-- re-render the current image (zoom change): raster/svg re-decorate at the
-- new display size with ONE convert pass (border/padding stay screen-pixel
-- thin, so they must not scale with the image); vector re-runs only
-- ghostscript + the card pass on the cached pdf — no LaTeX recompile
function M.rerender()
  local st = M.state
  if not st then
    return
  end
  cancel_idle()
  if st.compile_identity and (st.compile_identity ~= compile_key(st.subject)
      or (st.deps and not deps_valid(st.deps))) then
    M.preview({force = true, silent = true, mode = st.mode})
    return
  end
  local seq = latest()
  M._stage_timings = profile_on() and {} or nil
  M._pending = { key = state_key(st), mode = st.mode, seq = seq }
  if st.kind == "raster" or st.kind == "svg" then
    render_raster(st.subject, st.mode, seq, function(png, w, h, info)
      if seq ~= M._seq then
        return
      end
      M._pending = nil
      if not png then
        on_render_failure(w, { silent = true }, seq, st.mode)
        return
      end
      local prev_id = st.id
      st.id = next_real_id()
      st.w, st.h = w, h
      st.dw = (info and info.dw) or w
      st.dh = (info and info.dh) or h
      st.nw = (info and info.nw) or w
      st.nh = (info and info.nh) or h
      st.cols, st.rows = nil, nil
      st.key, st.win = state_key(st), { M._window_px() }
      local x, y = placement_pos(st.mode, st.dw, st.dh)
      emit_image(png, st.id, x, y, nil, nil, prev_id)
      -- raster workdirs hold nothing worth caching
      M._clean_workdirs(nil)
      vim.cmd("redraw")
    end)
    return
  end
  if not st.pdf or fn.filereadable(st.pdf) ~= 1 then
    M._pending = nil
    M.preview({force = true, silent = true, mode = st.mode})
    return
  end
  pdf_to_png(st.pdf, st.mode, seq, function(png, w, h)
    if seq ~= M._seq then
      return
    end
    M._pending = nil
    if not png then
      on_render_failure(w, { silent = true }, seq, st.mode)
      return
    end
    local prev_id = st.id
    st.id = next_real_id()
    st.w, st.h = w, h
    st.dw, st.dh = w, h
    st.cols, st.rows = nil, nil
    st.key, st.win = state_key(st), { M._window_px() }
    local x, y = placement_pos(st.mode, st.dw, st.dh)
    emit_image(png, st.id, x, y, nil, nil, prev_id)
    -- keep the workdir holding the cached pdf, drop the re-render's own
    M._clean_workdirs(st.dir)
    vim.cmd("redraw")
  end)
end

-- cycle the placement through the four corners (UR → LR → LL → UL)
function M.cycle()
  if not M.state then
    M.preview({ mode = "corner" })
    return
  end
  if M.state.mode ~= "corner" then
    M.preview({ mode = "corner", force = true })
    return
  end
  -- re-placing the live content cancels a pending Σ teardown
  cancel_idle()
  M._corner = (M._corner + 1) % 4
  place_state()
  vim.cmd("redraw")
end

-- remove the image from the terminal
function M.clear()
  cancel_idle()
  -- invalidate in-flight renders and re-renders: their callbacks must not
  -- resurrect anything after the clear
  latest()
  M.state = nil
  M._pending = nil
  teardown_owned()
end

-- toggle the auto preview (CursorHold + CursorMoved/WinEnter)
function M.toggle()
  local now = (vim.g.mathpreview_enabled == false)
  vim.g.mathpreview_enabled = now
  notify(now and "auto preview enabled" or "auto preview disabled",
    vim.log.levels.INFO)
  if not now then
    -- disabled: remove everything, including a pending Σ teardown
    M.clear()
  end
end

-- ---------------------------------------------------------------------------
-- auto preview: CursorHold fallback + immediate triggers (WinEnter,
-- CursorMoved).  A same-subject move in the same window does NOTHING (no
-- recompile, not even a re-place); leaving the subject swaps in the Σ icon.
-- ---------------------------------------------------------------------------
local function ft_allowed()
  local list = gvar("filetypes",
    { "tex", "latex", "markdown", "pandoc", "typst", "python", "julia" })
  for _, f in ipairs(list) do
    if f == vim.bo.filetype then
      return true
    end
  end
  return false
end

-- cheap dedupe key for the auto path (kind + subject + zoom)
local function auto_key(subject)
  return render_key(subject)
end

local function auto()
  if vim.g.mathpreview_enabled == false then
    return
  end
  if vim.bo.buftype ~= "" or not ft_allowed() then
    leave_subject()
    return
  end
  local subject = M.subject()
  if not subject then
    leave_subject()
    return
  end
  -- same subject in the same window: zero work at all (the image is already
  -- showing; re-entering it after the Σ swap is handled by M.preview below)
  if not M._idle and not M._pending and M.state and M.state.key == auto_key(subject)
      and vim.deep_equal(M.state.win, { M._window_px() }) then
    return
  end
  -- a compile for this exact subject is already running: let it finish
  -- instead of respawning it on every CursorMoved
  local mode = M.state and M.state.mode or "corner"
  local key = auto_key(subject)
  if M._pending and M._pending.key == key and M._pending.mode == mode then
    return
  end
  M.preview({ silent = true, mode = mode })
end

-- ---------------------------------------------------------------------------
-- setup
-- ---------------------------------------------------------------------------
function M.setup()
  local cmd = function(name, fn_, desc, nargs)
    api.nvim_create_user_command(name, fn_,
      { nargs = nargs or 0, desc = desc })
  end
  cmd("MathPreview", function() M.preview({ mode = "corner" }) end,
    "preview math/image under the cursor (kitty graphics)")
  cmd("MathPreviewFull", function() M.preview({ mode = "full" }) end,
    "preview math/image near-fullscreen")
  cmd("MathPreviewCycle", function() M.cycle() end,
    "cycle the math preview through the four corners")
  cmd("MathPreviewClear", function() M.clear() end,
    "remove the math preview image")
  cmd("MathPreviewToggle", function() M.toggle() end,
    "toggle the CursorHold auto math preview")
  cmd("MathPreviewZoom", function(a)
    M.zoom_set(a.args)
    M.rerender()
  end, "set the math preview zoom (0.5 .. 8)", 1)
  cmd("MathPreviewReset", function()
    M._corner = 0
    M.clear()
  end, "reset the math preview (default corner, image removed)")

  local map = function(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { desc = desc })
  end
  map("<leader>yp", "<Cmd>MathPreview<CR>", "math preview under cursor")
  map("<leader>yf", "<Cmd>MathPreviewFull<CR>", "math preview fullscreen")
  map("<leader>yc", "<Cmd>MathPreviewCycle<CR>", "cycle preview corner")
  map("<leader>yC", "<Cmd>MathPreviewClear<CR>", "clear math preview")
  map("<leader>yt", "<Cmd>MathPreviewToggle<CR>", "toggle auto math preview")
  map("<leader>y+", function() M.zoom_step(1.25) end, "math preview zoom in")
  map("<leader>y-", function() M.zoom_step(1 / 1.25) end, "math preview zoom out")

  local group = api.nvim_create_augroup("MathPreview", { clear = true })
  -- CursorHold is the fallback; CursorMoved/WinEnter make entering a math
  -- block (even with the cursor already inside it) preview immediately
  api.nvim_create_autocmd({ "CursorHold", "WinEnter", "CursorMoved" }, {
    group = group,
    callback = auto,
  })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      cell_cache = nil
    end,
  })
  api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- only preview-owned images: never wipe images of other applications
      M._seq = M._seq + 1
      M.state = nil
      M._pending = nil
      teardown_owned()
      if tmpdir_path then
        pcall(fn.delete, tmpdir_path, "rf")
      end
    end,
  })

  -- pre-render the hourglass / bug icons once (ImageMagick drawing, no
  -- LaTeX) so previews can show instant feedback
  M._gen_icons()
end

return M
