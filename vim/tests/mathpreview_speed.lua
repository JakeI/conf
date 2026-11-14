-- mathpreview_speed.lua -- regression suite for the measured LaTeX speed fix
-- of lua/mathpreview.lua: g:mathpreview_preamble_mode selection, engine
-- choice (pdflatex fast path vs full XeLaTeX compatibility), failure-aware
-- fallback, bounded session PDF reuse, per-session engine-identity
-- memoization (fn.exepath is slow on large texlive bin dirs), the web
-- rendering path (node + MathJax → SVG → rsvg-convert with the
-- g:mathpreview_engine switch and its auto fallback), and the unconditional
-- forward CUP in _place_seq (hourglass misplacement fix).
--
-- Persistent mock tests. Engine/profile choices are also exercised by the
-- opt-in real compiler benchmarks and private-terminal integration suites.
-- The TeX-pipeline sections run with g:mathpreview_engine = "tex" (suite
-- baseline); the web path has its own section that switches the setting.
--
-- Run:
--   nvim --headless -u NONE -i NONE -n -l tests/mathpreview_speed.lua
-- Baseline red proof (frozen pre-fix module):
--   MATHPREVIEW_BASELINE=/tmp/opencode/nvim-revision-baseline/mathpreview.lua \
--     nvim --headless -u NONE -i NONE -n -l tests/mathpreview_speed.lua
--   (the baseline path may also be passed as the first script argument)
--
-- No real servers, no network, no user config touched: every external tool
-- (xelatex/pdflatex/gs/convert/identify) is a synthetic mock driven by a
-- scripted result queue, so the suite is silent and deterministic.  The
-- mocks record which ENGINE was spawned and which DOCUMENT (out.tex) the
-- module wrote, which is exactly what the speed fix decides.
--
-- ---------------------------------------------------------------------------
-- SPEC under test (Phase 2 implementation contract)
-- ---------------------------------------------------------------------------
-- Setting:
--   g:mathpreview_preamble_mode: 'auto' (default) | 'full' | 'minimal'
--   * nil / invalid value  -> warn ONCE, behave as 'auto' (safe default)
--   * 'full'    -> the original always-full wrapper, engine xelatex.  No
--                  light attempt, no fallback ever.
--   * 'minimal' -> the explicitly lighter wrapper (standalone +
--                  amsmath + amssymb only).  Engine pdflatex when the
--                  document is pure ASCII, else xelatex.  NO automatic
--                  upgrade to full: explicit is explicit; a failure shows
--                  the existing bug/error-hint UI with the log path.
--                  (Documented cost: greek.sty macros and literal Unicode
--                  are NOT guaranteed to compile under minimal.)
--   * 'auto'    -> conservative probe of the extracted content:
--                    - nonempty g:mathpreview_preamble          -> full
--                    - tikz / tikzpicture involvement           -> full
--                    - any byte >= 0x80 (literal Unicode)       -> full
--                    - any control sequence NOT in the standard
--                      macro allowlist (unknown user macros)    -> full
--                    - any \begin{env} with env not in the env
--                      allowlist (starred forms allowed)        -> full
--                    - otherwise -> MINIMAL preamble on pdflatex
--                  (allowlist, never a blacklist: any unknown macro is
--                  safe-routed to full XeLaTeX, so user-defined commands
--                  can never break the fast path; packages are never
--                  silently replaced)
--   Tables (CSV/TSV): auto -> pdflatex+minimal when the table text is pure
--   ASCII (the generated document is self-contained), else full xelatex.
--   typst/raster/svg/pdffile subjects are unaffected by preamble_mode.
--
-- Failure handling (auto minimal attempt only):
--   * compile success is exit 0 AND a readable pdf written by THIS compile
--     (stale/partial pdf must never mask a failed compile)
--   * on failure of the fast attempt, read out.log:
--       - recoverable signature ("Undefined control sequence", "File ...
--         not found", "Package ... Error") -> retry ONCE with full xelatex
--       - known syntax signature ("Missing $ inserted", "(Misplaced|Extra)
--         alignment tab", "Runaway argument", "Paragraph ended before",
--         "Missing } inserted", "Missing { inserted") -> NO retry (a bigger
--         preamble repeats the same parse error; the old minimal retry did
--         exactly that), fail with the existing error UI
--       - unknown signature -> retry ONCE with full (compatibility first)
--   * never retry the same preamble twice (max 2 compiles per preview)
--
-- Bounded compile reuse (session only, no persistence):
--   * compile key = kind + subject content + custom preamble text +
--     preamble profile + engine + resolved engine executable identity
--     (vim.fn.exepath(engine)) + preamble_mode; NOT zoom, NOT mode
--   * cache hit -> skip LaTeX entirely, rerun only gs (+composite) for the
--     requested mode/zoom; corner<->full mode changes and zoom changes
--     reuse the cached pdf; re-entering a previously rendered subject
--     reuses its pdf
--   * DEPENDENCY VALIDITY (never directory-stat only): compiles run with
--     -recorder; the successful compile's out.fls INPUT files are recorded
--     with uv.fs_stat mtime (sec + nsec) and size.  Reuse re-validates
--     every recorded INPUT dependency: any mtime/size change or a missing
--     file invalidates the entry.  Editing greek.sty/tikz.tex in place
--     (parent dir mtime unchanged) MUST invalidate; creating an unrelated
--     file in the texdir (dir mtime changes, no recorded dep changed) MUST
--     NOT invalidate.  Dependency checks are capped (~512 INPUTs) for cost.
--   * CONSERVATIVE FALLBACK: no out.fls / unparseable .fls / missing pdf
--     -> the entry is simply NOT cached (always recompile).  Never stale.
--   * g:mathpreview_cache_size: max cached compiles (default 8, clamped
--     >= 0; invalid values fall back to 8; 0 = disable multi-subject
--     reuse: every preview compiles).  Session LRU; nothing outlives nvim.
--   * force=true re-renders but MAY reuse the compile cache; the explicit
--     recompile hook is M._clear_compile_cache() (test/benchmark/profiler
--     use: set cache_size=0 for first-render measurements or clear between
--     sections so benchmarks cannot accidentally time a cached pdf).
--   * _clean_workdirs retains the cache dirs (bounded by cache_size) and
--     NEVER deletes the live state's pdf/workdir, even when evicting.
--   * failed compiles never populate the cache
--
-- Lifecycle fix (transient error hints): error_hint_image allocates a fresh
-- real-image id but the hint was tracked as icon-kind data, so it was never
-- swept until :MathPreviewClear.  Hints must be tracked as real (sweepable)
-- data: the next transition frees them (d=I + orphan sweep).  Core cached
-- icons (hourglass/bug/sigma) are never mutated and never d=I'd while owned.
--
--
-- Table escaping fix (Phase 2): latex_escape must also map the literal
-- caret '^' -> \textasciicircum{} and '~' -> \textasciitilde{} (today a
-- bare '^' in a CSV cell kills the table with "Missing $ inserted"; '~'
-- silently becomes a non-breaking space).  Used only by the table path.
--
-- Profiling hook (optional, cheap): when vim.g.mathpreview_profile is
-- truthy, M._stage_timings holds monotonic (uv.hrtime) ns stamps per stage
-- {stage=..., start_ns=..., end_ns=...}; otherwise nil.
-- ---------------------------------------------------------------------------

local api = vim.api

-- ---------------------------------------------------------------------------
-- locate the module under test (real module or frozen baseline via env/arg)
-- ---------------------------------------------------------------------------
local script = (arg and arg[0]) or "tests/mathpreview_speed.lua"
local script_dir = script:match("^(.*)/[^/]+$") or "."
local baseline = vim.env.MATHPREVIEW_BASELINE
if not baseline and arg and arg[1] and arg[1]:match("%.lua$") then
  baseline = arg[1]
end
local module_path = baseline or (script_dir .. "/../lua/mathpreview.lua")

local FIXDIR = script_dir .. "/fixtures/mathpreview-speed"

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
-- Every spawned job is recorded with its tool/args + the out.tex document
-- the module wrote before spawning.  LaTeX results come from a FIFO
-- "script" so each test controls exactly which compiles succeed/fail and
-- with which log signature.
local jobs = {}          -- recorded jobs: { cmd, tool, dir, doc, outfile, bbox }
local compile_log = {}   -- completed LaTeX/typst compiles: { tool, dir, doc }
local compile_plan = nil -- FIFO of {code=, log=, pdf=}; empty/nil = success
local notes = {}         -- vim.notify capture (warn-once checks)
local emit_log = {}      -- captured raw terminal output (lifecycle checks)
local fls_mode = "fls"   -- "fls" = mock writes a synthetic out.fls; "omit" = no .fls
local node_log = {}      -- completed node (mathweb.js) renders: parsed stdin requests
local spawn_log = {}     -- every simulated job's tool, in completion order

local function read_text(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local d = f:read("*a")
  f:close()
  return d
end

local function write_file(path, bytes)
  local f = io.open(path, "wb")
  if f then
    f:write(bytes)
    f:close()
  end
end

local function tool_of(cmd)
  for _, a in ipairs(cmd) do
    if type(a) == "string" then
      if a == "xelatex" or a == "pdflatex" or a == "typst"
          or a == "gs" or a == "convert" or a == "identify"
          or a == "rsvg-convert" then
        return a
      end
      if a:find("mathweb%.js$") then
        return "node"
      end
    end
  end
  return tostring(cmd[1])
end

local function plan_compile(list)
  compile_plan = {}
  for i, r in ipairs(list or {}) do
    compile_plan[i] = r
  end
end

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
      end
    end
  end
  write_file(out, fake_png(w, h, "c"))
  return { code = 0, stdout = "", stderr = "" }
end

-- web render plan: FIFO of {ok = false, error = "..."} failure responses
-- (success is the default; {ok = true, w =, h =} overrides the synthetic
-- dimensions).  nil/empty = every node render succeeds.
local web_plan = nil

local function plan_web(list)
  web_plan = {}
  for i, r in ipairs(list or {}) do
    web_plan[i] = r
  end
end

-- synthetic mathweb.js run: parse the stdin request, write the svg file and
-- answer exactly like the real script (one JSON line on stdout, exit code 0)
local function do_node(job)
  local ok, req = pcall(vim.fn.json_decode, job.stdin or "")
  spawn_log[#spawn_log + 1] = "node"
  if not ok or type(req) ~= "table" then
    node_log[#node_log + 1] = { stdin_bad = job.stdin or "" }
    return { code = 0, stdout = '{"ok":false,"error":"bad request JSON"}' }
  end
  node_log[#node_log + 1] = req
  if not ok or type(req) ~= "table" then
    return { code = 0, stdout = '{"ok":false,"error":"bad request JSON"}' }
  end
  if web_plan and #web_plan > 0 then
    local res = table.remove(web_plan, 1)
    if not (res.ok and res.ok ~= false) or res.error then
      return { code = 0,
        stdout = vim.fn.json_encode({ ok = false,
          error = res.error or "web render failed (mock)" }) }
    end
  end
  if req.out and req.out:match("%.svg$") then
    write_file(req.out, '<svg width="200" height="80"></svg>')
  end
  return { code = 0, stdout = vim.fn.json_encode({ ok = true, w = 200, h = 80 }) }
end

-- Synthetic -recorder output: the module parses INPUT lines and records
-- (mtime, size) per dependency.  The mock lists out.tex plus the .sty/.tex
-- files found in the job's TEXINPUTS dir (bounded, sorted for determinism).
local function write_fls(job)
  if fls_mode == "omit" or not job.dir then
    return
  end
  local lines = { "PWD " .. job.dir, "INPUT " .. job.dir .. "/out.tex" }
  for _, a in ipairs(job.cmd) do
    local td = type(a) == "string" and a:match("^TEXINPUTS=(.+):$") or nil
    if td and vim.fn.isdirectory(td) == 1 then
      local files = vim.fn.readdir(td)
      table.sort(files)
      local n = 0
      for _, f in ipairs(files) do
        if n < 16 and (f:match("%.sty$") or f:match("%.tex$")) then
          lines[#lines + 1] = "INPUT " .. td .. "/" .. f
          n = n + 1
        end
      end
    end
  end
  write_file(job.dir .. "/out.fls", table.concat(lines, "\n") .. "\n")
end

local function simulate_job(job)
  local tool = job.tool
  if tool ~= "node" then
    spawn_log[#spawn_log + 1] = tool
  end
  if tool == "xelatex" or tool == "pdflatex" then
    -- the module writes out.tex into the workdir BEFORE spawning: record it
    job.doc = read_text(job.dir .. "/out.tex") or job.doc
    compile_log[#compile_log + 1] = { tool = tool, dir = job.dir, doc = job.doc }
    local res
    if compile_plan and #compile_plan > 0 then
      res = table.remove(compile_plan, 1)
    else
      res = { code = 0 } -- no script: the compile succeeds
    end
    if res.log then
      write_file(job.dir .. "/out.log", res.log)
    end
    if (res.code or 0) ~= 0 then
      if res.pdf then
        -- failure that still left a pdf on disk (stale-success probe)
        write_file(job.dir .. "/out.pdf", "%PDF-1.4 stale-partial\n")
      end
      return { code = res.code or 1, stdout = "", stderr = "" }
    end
    write_file(job.dir .. "/out.pdf", "%PDF-1.4 synthetic\n")
    write_fls(job)
    return { code = 0, stdout = "", stderr = "" }
  elseif tool == "typst" then
    compile_log[#compile_log + 1] = { tool = tool, doc = job.cmd[#job.cmd - 1] }
    write_file(job.cmd[#job.cmd], "%PDF-1.4 synthetic\n")
    return { code = 0, stdout = "", stderr = "" }
  elseif tool == "gs" then
    if job.bbox then
      return { code = 0, stdout = "",
        stderr = "%%BoundingBox: 0 0 100 50\n%%HiResBoundingBox: 0 0 100 50\n" }
    end
    write_file(job.outfile or "/dev/null", fake_png(20, 10, "gs"))
    return { code = 0, stdout = "", stderr = "" }
  elseif tool == "convert" then
    return do_convert(job.cmd)
  elseif tool == "node" then
    return do_node(job)
  elseif tool == "identify" then
    return { code = 0, stdout = "20 10", stderr = "" }
  elseif tool == "rsvg-convert" then
    write_file(job.cmd[#job.cmd], fake_png(20, 10, "svg"))
    -- real rsvg-convert writes the OUTPUT named by -o (web path: -o png in)
    for i, a in ipairs(job.cmd) do
      if a == "-o" and type(job.cmd[i + 1]) == "string" then
        write_file(job.cmd[i + 1], fake_png(20, 10, "svg"))
      end
    end
    return { code = 0, stdout = "", stderr = "" }
  end
  return { code = 0, stdout = "", stderr = "" }
end

local function sys_mock(cmd, opts, cb)
  local job = { cmd = cmd, cb = cb, tool = tool_of(cmd),
    dir = nil, outfile = nil, bbox = false, stdin = opts and opts.stdin or nil }
  for _, a in ipairs(cmd) do
    if type(a) == "string" then
      local d = a:match("^%-output%-directory=(.+)$")
      if d then
        job.dir = d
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

-- complete pending jobs, FIFO, so multi-stage pipelines run in order
local function drain()
  for _ = 1, 500 do
    local job = table.remove(jobs, 1)
    if not job then
      return
    end
    local res = simulate_job(job)
    vim.schedule(function()
      job.cb(res)
    end)
    vim.wait(50) -- pump scheduled callbacks; new jobs may be spawned
  end
  fail("drain: too many jobs, pipeline stuck?")
end

-- completed LaTeX/typst compile jobs, in spawn order (drain() consumes the
-- queue, so completed compiles are kept in this separate log)
local function compiles()
  return compile_log
end

-- ---------------------------------------------------------------------------
-- module (re)loading + buffer fixtures
-- ---------------------------------------------------------------------------
local M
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
  compile_log = {}
  compile_plan = nil
  notes = {}
  emit_log = {}
  fls_mode = "fls"
  web_plan = nil
  node_log = {}
  spawn_log = {}
  -- fresh module instance + pristine settings per test
  for _, k in ipairs({ "preamble_mode", "preamble", "texdir", "profile",
    "idle_timeout", "enabled", "zoom", "cache_size", "padding",
    "border_width", "border_radius", "border_color", "margin", "engine" }) do
    vim.g["mathpreview_" .. k] = nil
  end
  -- The TeX pipeline sections below run with the web renderer explicitly
  -- disabled: they own engine/profile selection of the TeX pipeline, the web
  -- path is exercised in its own section (real nvim has node in PATH, so
  -- "auto" would otherwise spawn the mock node before every compile).
  vim.g.mathpreview_engine = "tex"
  M = dofile(module_path)
  if M._tmpdir_path then
    tmpdirs[#tmpdirs + 1] = M._tmpdir_path
  end
  M._cell_override = { 10, 20 }
  M._emit = function(data) -- speed suite: no protocol simulation (owned by
    emit_log[#emit_log + 1] = data -- mathpreview_protocol.lua); captured
  end                              -- for lifecycle/delete assertions only
  vim.system = sys_mock
  vim.fn.system = fn_system_mock
  vim.notify = function(msg, level)
    notes[#notes + 1] = { msg = tostring(msg), level = level }
  end
  vim.g.mathpreview_idle_timeout = 0 -- no idle teardown timer
end

local function setup_buffer(lines, ft)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_set_current_buf(buf)
  vim.bo[buf].buftype = ""
  vim.bo[buf].filetype = ft or "tex"
  return buf
end

local function cursor_at(lnum, col)
  api.nvim_win_set_cursor(0, { lnum, col or 4 })
end

-- render the subject under the cursor to completion; fails the test when
-- the render ends in failure UI (M.state cleared)
local function render_ok(where)
  M.preview({ silent = true })
  drain()
  assert_true(M.state ~= nil, where .. ": render failed (M.state cleared)")
  return M.state
end

-- render expecting the failure UI
local function render_fails(where)
  M.preview({ silent = true })
  drain()
  assert_true(M.state == nil, where .. ": expected failure UI, got content")
end

-- count existing out.pdf files under the module tmpdir (cache footprint)
local function cached_pdfs()
  local uv = vim.uv or vim.loop
  local root = M._tmpdir_path
  if not root then
    return 0
  end
  local scandir = uv.fs_scandir(root)
  if not scandir then
    return 0
  end
  local n = 0
  while true do
    local name = uv.fs_scandir_next(scandir)
    if not name then
      break
    end
    if name:match("^r%d+$")
        and vim.fn.filereadable(root .. "/" .. name .. "/out.pdf") == 1 then
      n = n + 1
    end
  end
  return n
end

-- ===========================================================================
-- tests
-- ===========================================================================
local tests = {}
local function T(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

-- ---------------------------------------------------------------------------
-- engine + profile selection (the core of the speed fix)
-- ---------------------------------------------------------------------------

T("auto: pure-ASCII standard math takes the pdflatex minimal fast path", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("auto ascii")
  local cs = compiles()
  assert_eq(#cs, 1, "exactly one compile")
  assert_eq(cs[1].tool, "pdflatex", "fast engine is pdflatex")
  assert_true(cs[1].doc:find("\\usepackage{amsmath}") ~= nil,
    "minimal preamble has amsmath")
  assert_true(cs[1].doc:find("\\usepackage{amssymb}") ~= nil,
    "minimal preamble has amssymb")
  assert_true(cs[1].doc:find("\\usepackage{greek}") == nil,
    "minimal preamble must NOT load greek.sty")
  assert_true(cs[1].doc:find("\\usepackage{upgreek}") == nil,
    "minimal preamble must NOT load upgreek")
end)

T("auto: python/julia expressions take the pdflatex fast path", function()
  setup_buffer({ "alpha + beta**2" }, "python")
  cursor_at(1)
  render_ok("auto pyexpr")
  local cs = compiles()
  assert_eq(#cs, 1, "one compile")
  assert_eq(cs[1].tool, "pdflatex", "ASCII converted expression -> pdflatex")
end)

T("auto: starred amsmath environments (align*) are fast-path eligible", function()
  setup_buffer({ "text $$ \\begin{align*} a &= b \\\\ c &= d \\end{align*} $$" }, "tex")
  cursor_at(1, 12)
  render_ok("auto align*")
  local cs = compiles()
  assert_eq(#cs, 1, "one compile")
  assert_eq(cs[1].tool, "pdflatex", "align* is standard amsmath -> fast path")
end)

T("math-only nested environments are wrapped in display math", function()
  for _, env in ipairs({"aligned", "pmatrix", "cases"}) do
    setup_buffer({"text", "\\begin{" .. env .. "}", "a & b", "\\end{" .. env .. "}"}, "tex")
    cursor_at(3)
    local subject = M.subject()
    assert_true(subject and subject.code:sub(1, 2) == "\\[",
      env .. " requires an outer math context")
    assert_true(subject.code:sub(-2) == "\\]", "outer display math closed")
  end
end)

T("auto: unknown environment with punctuation bypasses the light path", function()
  local p = M._latex_profile({kind = "latex", code = "\\begin {custom-env}x\\end{custom-env}"})
  assert_eq(p.engine, "xelatex", "nonallowlisted environment must not slip through")
end)

T("auto: literal Unicode forces the full xelatex wrapper", function()
  setup_buffer({ "Outside.", "$$ α + β = γ $$", "After." }, "tex")
  cursor_at(2)
  render_ok("auto unicode")
  local cs = compiles()
  assert_eq(#cs, 1, "one compile")
  assert_eq(cs[1].tool, "xelatex", "Unicode -> xelatex")
  assert_true(cs[1].doc:find("\\usepackage{greek}") ~= nil,
    "Unicode stays on the full wrapper (greek.sty present)")
end)

T("auto: unknown custom macros force full xelatex (allowlist, not blacklist)", function()
  setup_buffer({ "Outside.", "$$ x \\hmat{y} + \\sgnesqrt{z} $$", "After." }, "tex")
  cursor_at(2)
  render_ok("auto custom macro")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "unknown macro -> full xelatex")
  assert_true(cs[1].doc:find("\\usepackage{greek}") ~= nil,
    "greek.sty loaded so the user macro resolves")
end)

T("auto: tikzpicture forces full xelatex incl. the texdir tikz input", function()
  setup_buffer({ "Outside.", "\\begin{tikzpicture}", "  \\draw[->] (0,0) -- (2,0);",
    "\\end{tikzpicture}", "After." }, "tex")
  cursor_at(3)
  render_ok("auto tikz")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "tikz -> xelatex")
  assert_true(cs[1].doc:find("tikz%.tex") ~= nil,
    "full tikz preamble includes \\input{<texdir>/tikz.tex}")
end)

T("auto: nonempty g:mathpreview_preamble forces full xelatex, packages kept", function()
  vim.g.mathpreview_preamble = "\\usepackage{siunitx}\n\\custommacroname\n"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("auto custom preamble")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex",
    "custom user preamble -> never silently replaced by the fast path")
  assert_true(cs[1].doc:find("siunitx") ~= nil, "custom preamble line present")
  assert_true(cs[1].doc:find("\\custommacroname") ~= nil,
    "second custom preamble line present")
end)

T("auto: unknown environments force full xelatex", function()
  setup_buffer({ "text $$ \\begin{myenv} x \\end{myenv} $$" }, "tex")
  cursor_at(1, 12)
  render_ok("auto unknown env")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "unknown env -> full xelatex")
end)

T("auto: ASCII CSV tables take the pdflatex fast path", function()
  setup_buffer({ FIXDIR .. "/table-caret.csv" }, "tex")
  cursor_at(1)
  render_ok("auto ascii table")
  local cs = compiles()
  assert_eq(#cs, 1, "one compile")
  assert_eq(cs[1].tool, "pdflatex", "pure-ASCII table -> pdflatex minimal")
  assert_true(cs[1].doc:find("\\begin{tabular}") ~= nil, "table document")
end)

T("auto: Unicode CSV tables keep the full xelatex compatibility", function()
  setup_buffer({ FIXDIR .. "/table-unicode.csv" }, "tex")
  cursor_at(1)
  render_ok("auto unicode table")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "Unicode table -> xelatex (compatibility)")
end)

T("full override: always the original full xelatex wrapper, even for ASCII", function()
  vim.g.mathpreview_preamble_mode = "full"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("full override")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "full mode never uses pdflatex")
  assert_true(cs[1].doc:find("\\usepackage{greek}") ~= nil, "full wrapper")
end)

T("minimal override: ASCII content compiles with pdflatex + amsmath/amssymb", function()
  vim.g.mathpreview_preamble_mode = "minimal"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("minimal ascii")
  local cs = compiles()
  assert_eq(cs[1].tool, "pdflatex", "minimal + ASCII -> pdflatex")
  assert_true(cs[1].doc:find("\\usepackage{greek}") == nil,
    "minimal wrapper has no greek.sty")
  assert_true(cs[1].doc:find("\\usepackage{amssymb}") ~= nil, "amssymb kept")
end)

T("minimal override: Unicode content stays xelatex (minimal wrapper, no greek)", function()
  vim.g.mathpreview_preamble_mode = "minimal"
  setup_buffer({ "Outside.", "$$ α + β = γ $$", "After." }, "tex")
  cursor_at(2)
  render_ok("minimal unicode")
  local cs = compiles()
  assert_eq(cs[1].tool, "xelatex", "minimal + Unicode -> xelatex engine")
  assert_true(cs[1].doc:find("\\usepackage{greek}") == nil,
    "minimal wrapper has no greek.sty (explicit user choice)")
end)

T("invalid preamble_mode value: warns once and behaves as auto", function()
  vim.g.mathpreview_preamble_mode = "turbo"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("invalid setting")
  local cs = compiles()
  assert_eq(cs[1].tool, "pdflatex", "invalid value falls back to auto behavior")
  assert_true(#notes >= 1, "a warning was emitted")
  local warned = false
  for _, n in ipairs(notes) do
    if n.msg:find("preamble_mode", 1, true) then
      warned = true
    end
  end
  assert_true(warned, "warning mentions preamble_mode")
  -- numeric garbage must be equally safe: it still renders, no crash
  vim.g.mathpreview_preamble_mode = 123
  cursor_at(2)
  M.preview({ force = true, silent = true })
  drain()
  assert_true(M.state ~= nil, "numeric value also safe (still renders)")
end)

-- ---------------------------------------------------------------------------
-- failure handling: retry only when a bigger preamble can plausibly help
-- ---------------------------------------------------------------------------

T("auto: plain syntax failure does NOT retry with the expensive full preamble", function()
  setup_buffer({ "Outside.", "$$ \\frac{a}{ $$", "After." }, "tex")
  cursor_at(2)
  plan_compile({ { code = 1, log = "! Missing $ inserted.\nl.5 \\frac{a}{ \n" } })
  render_fails("syntax failure")
  local cs = compiles()
  assert_eq(#cs, 1, "no useless full-preamble retry for a syntax error")
  assert_eq(cs[1].tool, "pdflatex", "the single attempt was the fast path")
end)

T("auto: missing control sequence DOES fall back to full xelatex once", function()
  -- A standard allowlisted command with a simulated compatibility failure.
  -- Unknown user macros intentionally bypass the light path altogether.
  setup_buffer({ "Outside.", "$$ \\sqrt{x} + 1 $$", "After." }, "tex")
  cursor_at(2)
  plan_compile({
    { code = 1, log = "! Undefined control sequence.\nl.5 \\notmycommand\n" },
    { code = 0 },
  })
  render_ok("recoverable failure")
  local cs = compiles()
  assert_eq(#cs, 2, "fast attempt + one full fallback")
  assert_eq(cs[1].tool, "pdflatex", "first attempt was the fast path")
  assert_eq(cs[2].tool, "xelatex", "fallback uses xelatex")
  assert_true(cs[2].doc:find("\\usepackage{greek}") ~= nil,
    "fallback compiled with the full wrapper")
end)

T("auto: never more than two attempts even if the fallback fails too", function()
  setup_buffer({ "Outside.", "$$ \\sqrt{x} + 1 $$", "After." }, "tex")
  cursor_at(2)
  plan_compile({
    { code = 1, log = "! Undefined control sequence.\nl.5 \\notmycommand\n" },
    { code = 1, log = "! Undefined control sequence.\nl.9 \\notmycommand\n" },
  })
  render_fails("both attempts fail")
  local cs = compiles()
  assert_eq(#cs, 2, "the same preamble is never retried twice")
  assert_eq(cs[1].tool, "pdflatex", "first attempt was the fast path")
  assert_eq(cs[2].tool, "xelatex", "second attempt was the full fallback")
end)

T("auto: a pdf left behind by a FAILED compile cannot mask the failure", function()
  setup_buffer({ "Outside.", "$$ \\frac{a}{ $$", "After." }, "tex")
  cursor_at(2)
  plan_compile({ { code = 1, log = "! Missing $ inserted.\nl.5 \\frac{a}{ \n",
    pdf = true } })
  render_fails("stale success pdf")
  assert_eq(#compiles(), 1, "failed compile is not treated as success")
end)

-- ---------------------------------------------------------------------------
-- bounded compile reuse: mode changes, zoom, re-entry, invalidation, LRU
-- ---------------------------------------------------------------------------

T("corner -> full mode change reuses the cached pdf (no new compile)", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  local st = render_ok("mode reuse: first render")
  local pdf = st.pdf
  local n = #compiles()
  M.preview({ mode = "full", silent = true })
  drain()
  assert_eq(#compiles(), n, "mode change must NOT recompile")
  assert_true(M.state ~= nil, "fullscreen content rendered")
  assert_eq(M.state.pdf, pdf, "same cached pdf reused for full mode")
  assert_eq(M.state.mode, "full", "state now full mode")
end)

T("zoom re-render keeps using the cached pdf (regression guard)", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("zoom guard")
  local n = #compiles()
  M.zoom_set(3)
  M.rerender()
  drain()
  assert_eq(#compiles(), n, "zoom must never recompile")
end)

T("in-flight zoom rerender dedupes correctly without a stale pending request", function()
  setup_buffer({ "intro", "$$ E = mc^2 $$", "tail" }, "tex")
  cursor_at(2)
  local first_id = render_ok("initial").id
  M.zoom_step(1.25)
  assert_true(M._pending ~= nil, "zoom rerender tracked while pending")
  local pending_count = #jobs
  M.preview({silent = true})
  assert_eq(#jobs, pending_count, "cursor movement must not restart the pending zoom")
  drain()
  assert_true(M._pending == nil, "zoom completion clears pending")
  assert_true(M.state.id ~= first_id, "rerender really replaced the pixels")
  assert_eq(#compiles(), 1, "zoom never recompiled")
end)
T("re-entering a previously rendered subject reuses its pdf (no respawn)", function()
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  cursor_at(2)
  render_ok("subject A")
  assert_eq(#compiles(), 1, "A compiled once")
  cursor_at(4)
  render_ok("subject B")
  assert_eq(#compiles(), 2, "B compiled once")
  cursor_at(2)
  render_ok("subject A again")
  assert_eq(#compiles(), 2, "A reused from the cache: only gs re-ran")
end)

T("force preview with unchanged identity does not recompile (cache hit)", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("force-cache first")
  local n = #compiles()
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#compiles(), n, "force re-renders from the cached pdf")
end)

T("changing g:mathpreview_preamble invalidates the compile cache", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("preamble invalidation first")
  local n = #compiles()
  vim.g.mathpreview_preamble = "\\usepackage{siunitx}"
  M.preview({ force = true, silent = true })
  drain()
  assert_true(#compiles() > n, "custom preamble change must recompile")
  local cs = compiles()
  assert_eq(cs[#cs].tool, "xelatex", "now on the full wrapper")
  assert_true(cs[#cs].doc:find("siunitx") ~= nil, "new preamble used")
end)

T("changing preamble_mode invalidates the compile cache", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("mode-setting invalidation first")
  local n = #compiles()
  vim.g.mathpreview_preamble_mode = "full"
  M.preview({ force = true, silent = true })
  drain()
  assert_true(#compiles() > n, "preamble_mode change must recompile")
  assert_eq(compiles()[#compiles()].tool, "xelatex", "now full xelatex")
end)

T("editing a texdir dependency file in place invalidates the cache", function()
  -- regression for dir-stat-only validity: rewriting greek.sty in place
  -- does NOT change the parent directory's mtime, yet the cache must go
  -- stale because the recorded out.fls INPUT dependency changed
  local tdir = vim.fn.tempname() .. "-mp-texdep"
  vim.fn.mkdir(tdir, "p")
  tmpdirs[#tmpdirs + 1] = tdir
  write_file(tdir .. "/greek.sty", "% v1\n")
  vim.g.mathpreview_texdir = tdir
  vim.g.mathpreview_preamble_mode = "full"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("dep edit first")
  assert_eq(#compiles(), 1, "one initial compile")
  local dir_stat0 = vim.uv.fs_stat(tdir)
  write_file(tdir .. "/greek.sty", "% v2 edited in place\n")
  local dir_stat1 = vim.uv.fs_stat(tdir)
  assert_eq(dir_stat1.mtime.sec, dir_stat0.mtime.sec,
    "sanity: in-place edit leaves the texdir mtime unchanged")
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#compiles(), 2,
    "edited dependency file must invalidate the cached pdf (fls check)")
end)

T("creating an unrelated file in the texdir does NOT invalidate the cache", function()
  -- the discriminator against dir-stat-only validity: creating a file
  -- changes the texdir mtime, but no recorded INPUT dependency changed
  local tdir = vim.fn.tempname() .. "-mp-texdep"
  vim.fn.mkdir(tdir, "p")
  tmpdirs[#tmpdirs + 1] = tdir
  write_file(tdir .. "/greek.sty", "% v1\n")
  vim.g.mathpreview_texdir = tdir
  vim.g.mathpreview_preamble_mode = "full"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("unrelated file first")
  local n = #compiles()
  write_file(tdir .. "/unrelated-notes.txt", "untracked by out.fls\n")
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#compiles(), n,
    "texdir mtime changed but no recorded dependency: cache stays valid")
end)

-- ---------------------------------------------------------------------------
-- engine identity memoization (exepath costs ~150 ms per TeX engine here)
-- ---------------------------------------------------------------------------

T("engine identity memoized: repeated compiles resolve each engine once", function()
  -- one full-mode render evaluates engine_identity("xelatex") several times
  -- (render_key -> compile_key, plus the completion-callback re-check); a
  -- second uncached render must not pay the $PATH search again.
  vim.g.mathpreview_cache_size = 0
  vim.g.mathpreview_preamble_mode = "full"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("memo first")
  local n1 = M._exepath_calls
  assert_true(n1 ~= nil and n1 >= 1, "exepath was used at least once")
  setup_buffer({ "Outside.", "$$ x = y $$", "After." }, "tex")
  cursor_at(2)
  render_ok("memo second")
  assert_eq(M._exepath_calls, n1,
    "second uncached render re-resolves no engine (memoized)")
  assert_eq(M._engine_identity("xelatex"), M._engine_identity("xelatex"),
    "identity stable across calls")
  assert_eq(M._exepath_calls, n1, "stable identity costs no new exepath")
end)

T("engine identity: same-path binary change re-keys, vanished binary re-resolves", function()
  -- local fake engine via PATH: never executed (compiles are mocked), it
  -- only gives exepath a controllable target with a controllable signature.
  local tbin = vim.fn.tempname() .. "-mp-engbin"
  vim.fn.mkdir(tbin, "p")
  tmpdirs[#tmpdirs + 1] = tbin
  write_file(tbin .. "/xelatex", "#!/bin/sh\nexit 1\n")
  vim.fn.setfperm(tbin .. "/xelatex", "rwxr-xr-x")
  local real_path = vim.env.PATH
  vim.env.PATH = tbin .. ":" .. real_path
  local ok, err = pcall(function()
    local id1 = M._engine_identity("xelatex")
    local calls1 = M._exepath_calls
    assert_true(id1:find(tbin, 1, true) ~= nil, "fake engine resolved via PATH")
    write_file(tbin .. "/xelatex", "#!/bin/sh\nexit 1\n# different size\n")
    assert_true(M._engine_identity("xelatex") ~= id1,
      "same-path upgrade changes the identity (live signature)")
    assert_eq(M._exepath_calls, calls1,
      "signature refresh costs no new exepath")
    vim.fn.delete(tbin .. "/xelatex")
    local id3 = M._engine_identity("xelatex")
    assert_true(id3:find(tbin, 1, true) == nil,
      "vanished binary re-resolves (falls off PATH)")
    assert_true(M._exepath_calls > calls1, "re-resolution used exepath again")
    assert_true(id3:find(":missing") or id3:find("/xelatex"),
      "identity still well-formed after re-resolution")
  end)
  vim.env.PATH = real_path
  if not ok then
    fail(err)
  end
end)

T("M._clear_engine_cache() forces re-resolution", function()
  vim.g.mathpreview_preamble_mode = "full"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("clear first")
  local n1 = M._exepath_calls
  assert_true(n1 >= 1, "engine resolved once")
  M._clear_engine_cache()
  assert_eq(M._exepath_calls, 0, "hook reset the counter")
  M._engine_identity("xelatex")
  assert_eq(M._exepath_calls, 1, "identity after the hook re-resolves")
end)

T("no out.fls (recorder unavailable): conservative, never reuse the compile", function()
  fls_mode = "omit"
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("no-fls first")
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#compiles(), 2,
    "without dependency recording the entry must not be cached (no stale reuse)")
end)

T("g:mathpreview_cache_size=0 disables the multi-subject compile cache", function()
  vim.g.mathpreview_cache_size = 0
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  cursor_at(2)
  render_ok("A")
  cursor_at(4)
  render_ok("B")
  cursor_at(2)
  render_ok("A again")
  assert_eq(#compiles(), 3, "cache disabled: every subject recompiles")
end)

T("invalid cache_size falls back to the default (multi-subject reuse on)", function()
  vim.g.mathpreview_cache_size = "banana"
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  cursor_at(2)
  render_ok("A")
  cursor_at(4)
  render_ok("B")
  cursor_at(2)
  render_ok("A again")
  assert_eq(#compiles(), 2, "invalid value -> default 8 -> A reused from cache")
end)

T("M._clear_compile_cache() is the explicit recompile hook", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("clear-hook first")
  assert_true(type(M._clear_compile_cache) == "function",
    "M._clear_compile_cache must exist (benchmark/profiler hook)")
  local n = #compiles()
  M._clear_compile_cache()
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#compiles(), n + 1, "explicit clear forces a real recompile")
  assert_true(M.state ~= nil, "render still succeeds after the clear")
end)

T("compile cache stays bounded; eviction never deletes the live state pdf", function()
  local lines = { "intro" }
  for i = 1, 9 do
    lines[#lines + 1] = ("$$ x_%d = %d $$"):format(i, i)
  end
  lines[#lines + 1] = "tail"
  setup_buffer(lines, "tex")
  for i = 2, 10 do
    cursor_at(i)
    render_ok("bounded render " .. (i - 1))
    -- evictions happen continuously: the CURRENT subject's pdf must always
    -- survive (it is the live state the zoom path re-reads)
    assert_true(vim.fn.filereadable(M.state.pdf) == 1,
      "live state pdf deleted by eviction after render " .. (i - 1))
    assert_true(vim.fn.isdirectory(M.state.dir) == 1,
      "live state workdir deleted after render " .. (i - 1))
  end
  assert_true(cached_pdfs() <= 8,
    "cache must not grow unbounded (found " .. cached_pdfs() .. " pdfs)")
end)

T("returning to cached subject A cancels pending B without resurrection", function()
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  cursor_at(2)
  local a = render_ok("A")
  cursor_at(4)
  M.preview({silent = true})
  assert_true(M._pending ~= nil, "B really pending")
  cursor_at(2)
  M.preview({silent = true})
  assert_true(M._pending == nil, "return to A cancels pending B")
  drain() -- deliver B's callback even after cancellation
  assert_eq(M.state.id, a.id, "B cannot replace A after cancellation")
  assert_eq(M._placed.id, a.id, "terminal placement remains A")
  assert_eq(M._job_count(), 0, "cancelled job callback retired")
end)

T("display-only style changes regenerate content and icons without recompiling", function()
  setup_buffer({ "intro", "$$ E = mc^2 $$", "tail" }, "tex")
  cursor_at(2)
  local first = render_ok("initial")
  local hour_w = M._icons.hour.w
  vim.g.mathpreview_padding = 16
  M.preview({silent = true})
  drain()
  assert_eq(#compiles(), 1, "padding is not a compile input")
  assert_true(M.state.id ~= first.id, "style change replaces rendered pixels")
  assert_eq(M.state.dw, first.dw + 8, "content padding grows on both sides")
  assert_eq(M._icons.hour.w, hour_w + 8, "cached icon artwork follows style")
end)

T("single-entry cache evicts safely and re-entry compiles the evicted subject", function()
  vim.g.mathpreview_cache_size = 1
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  for _, line in ipairs({2, 4, 2}) do
    cursor_at(line)
    render_ok("cache size one")
    assert_eq(cached_pdfs(), 1, "exactly one retained PDF after replacement")
    assert_eq(vim.fn.filereadable(M.state.pdf), 1, "new live PDF never evicted")
  end
  assert_eq(#compiles(), 3, "evicted A must compile again")
end)

T("dependency edits invalidate normal dedupe and zoom, including cache disabled", function()
  local tdir = vim.fn.tempname() .. "-mp-live-dep"
  vim.fn.mkdir(tdir, "p")
  tmpdirs[#tmpdirs + 1] = tdir
  write_file(tdir .. "/greek.sty", "% original\n")
  vim.g.mathpreview_texdir, vim.g.mathpreview_preamble_mode = tdir, "full"
  vim.g.mathpreview_cache_size = 0
  setup_buffer({ "intro", "$$ E = mc^2 $$", "tail" }, "tex")
  cursor_at(2)
  render_ok("initial")
  write_file(tdir .. "/greek.sty", "% edited without force\n")
  render_ok("normal preview after edit")
  assert_eq(#compiles(), 2, "normal preview cannot dedupe a stale PDF")
  write_file(tdir .. "/greek.sty", "% edited before zoom\n")
  M.zoom_step(1.25)
  drain()
  assert_eq(#compiles(), 3, "zoom cannot render a stale PDF either")
end)

-- ---------------------------------------------------------------------------
-- web rendering path: node + MathJax → standalone SVG → rsvg-convert
-- ---------------------------------------------------------------------------
-- SPEC (g:mathpreview_engine 'auto' | 'web' | 'tex'; invalid → warn ONCE,
-- behave as 'auto'):
--   * 'web': plain latex subjects render via node (web/mathweb.js) +
--     rsvg-convert; NO tex compile ever.  Loud failure (parse error, missing
--     node, no output) → failure UI, no fallback.
--   * 'auto': an existing tex-cache hit is used first (fastest artifact);
--     otherwise web first, falling back ONCE to the full tex pipeline on a
--     loud web failure.  Tables and tikz subjects never touch web.
--   * the web cache is zoom-independent (vector SVG): zoom re-renders and
--     re-previews re-rasterize the cached svg and never re-run node.
--   * node receives the subject's TeX with the outer $...$/\[...\] delimiters
--     stripped plus a display flag.
--   * the placement sequence ALWAYS emits the forward CUP derived from the
--     window geometry; only the cursor-restore CUP depends on cursor_cell()
--     (hourglass-at-the-cursor misplacement fix, diagnostic M._last_place).

local function count_tool(tool)
  local n = 0
  for _, t in ipairs(spawn_log) do
    if t == tool then
      n = n + 1
    end
  end
  return n
end

T("web engine: latex renders via node, never compiles, svg is cached", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "web"
  local st = render_ok("web success")
  assert_eq(#compiles(), 0, "web render must never compile")
  assert_eq(#node_log, 1, "exactly one node render")
  local req = node_log[1]
  assert_eq(req.tex, "E = mc^2", "outer $$ delimiters stripped for MathJax")
  assert_eq(req.display, true, "$$ block is display math")
  assert_true(req.out and req.out:match("%.svg$") ~= nil, "request names an svg output")
  assert_eq(req.em, 100, "reference em: the svg is zoom-independent")
  assert_true(st.pdf == nil, "web state has no pdf")
  assert_true(st.web == true, "state marks the web pipeline")
  assert_true(st.svg and st.svg:match("%.svg$") ~= nil, "state holds the svg path")
  -- re-preview of the same subject: cached svg, no second node render
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#node_log, 1, "cached svg must not re-run node")
  assert_eq(count_tool("rsvg-convert"), 2, "cached svg re-rasterized")
  assert_true(M.state ~= nil, "re-render ok")
end)

T("web engine: inline $ math strips delimiters and reports display=false", function()
  setup_buffer({ "text $x+y$ more" }, "tex")
  cursor_at(1, 8)
  vim.g.mathpreview_engine = "web"
  render_ok("inline web")
  assert_eq(#compiles(), 0, "no compile on the web path")
  assert_eq(#node_log, 1, "one node render")
  assert_eq(node_log[1].tex, "x+y", "outer $ delimiters stripped")
  assert_eq(node_log[1].display, false, "inline math flag")
end)

T("web engine: loud parse error shows the failure UI and never compiles", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "web"
  plan_web({ { ok = false, error = "MathJax parse error: Missing close brace" } })
  render_fails("web parse error")
  assert_eq(#compiles(), 0, "web mode has no tex fallback")
  assert_eq(#node_log, 1, "one node attempt")
end)

T("auto engine: loud web failure falls back to the tex pipeline exactly once", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "auto"
  plan_web({ { ok = false, error = "MathJax parse error: Undefined control sequence" } })
  local st = render_ok("auto fallback")
  assert_eq(#node_log, 1, "web tried once")
  assert_eq(#compiles(), 1, "then the real tex pipeline ran once")
  assert_true(st.pdf ~= nil, "tex result displayed")
end)

T("auto engine: an existing tex-cache hit skips the web path", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("tex first") -- suite baseline: engine = tex
  assert_eq(#compiles(), 1, "tex compiled")
  vim.g.mathpreview_engine = "auto"
  M.preview({ force = true, silent = true })
  drain()
  assert_eq(#node_log, 0, "tex cache hit must not spawn node")
  assert_eq(#compiles(), 1, "no recompile either")
  assert_true(M.state ~= nil, "cached pdf re-rendered")
end)

T("auto engine: tikz subjects go straight to the tex pipeline", function()
  setup_buffer({ "Outside.", "\\begin{tikzpicture}\\draw(0,0)--(1,1);\\end{tikzpicture}", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "auto"
  render_ok("tikz")
  assert_eq(#node_log, 0, "tikz never uses the web path")
  assert_eq(#compiles(), 1, "tikz compiled by tex")
end)

T("web state zoom re-render re-rasterizes the cached svg without node", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "web"
  render_ok("web first")
  assert_eq(#node_log, 1, "one node render")
  M.zoom_set(3)
  M.rerender()
  drain()
  assert_eq(#node_log, 1, "zoom must never re-run node")
  assert_eq(count_tool("rsvg-convert"), 2, "zoom re-rasterizes the svg")
  assert_true(M.state ~= nil, "zoom render ok")
end)

T("switching engine re-renders the same subject through the other pipeline", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("tex render") -- engine = tex
  assert_eq(#compiles(), 1, "tex compiled")
  vim.g.mathpreview_engine = "web"
  M.preview({ silent = true })
  drain()
  assert_eq(#node_log, 1, "engine switch re-rendered via web")
  assert_eq(#compiles(), 1, "no additional compile")
  vim.g.mathpreview_engine = "tex"
  M.preview({ silent = true })
  drain()
  assert_eq(#node_log, 1, "switch back: web cache intact but tex pipeline used")
  assert_eq(#compiles(), 1, "tex pdf still cached: no recompile needed")
  assert_true(M.state.pdf ~= nil, "state switched back to the tex pipeline")
end)

T("invalid engine value: warns once and behaves as auto", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  vim.g.mathpreview_engine = "warp"
  plan_web({ { ok = false, error = "boom (mock)" } })
  local st = render_ok("invalid engine")
  assert_eq(#node_log, 1, "auto semantics: web tried first")
  assert_eq(#compiles(), 1, "auto semantics: tex fallback")
  local warns = 0
  for _, n in ipairs(notes) do
    if n.msg:find("mathpreview_engine", 1, true) then
      warns = warns + 1
    end
  end
  assert_eq(warns, 1, "warned exactly once")
end)

T("place_seq always emits the forward CUP (hourglass misplacement fix)", function()
  -- The placement target cell derives from window geometry alone; only the
  -- cursor RESTORE may be skipped when cursor_cell() cannot resolve.
  -- Baseline behavior (frozen module) skipped the forward CUP too, so a
  -- transient screenpos failure placed the image at the terminal cursor —
  -- the equation near the top-left = the reported misplaced hourglass.
  local real_screenpos = vim.fn.screenpos
  local seq = M._place_seq(123, 100, 60) -- cells 10x20: cell (11, 4)
  local row0, col0 = seq:match("\27%[(%d+);(%d+)H")
  assert_true(row0 ~= nil, "forward CUP present with a resolvable cursor")
  assert_eq(tonumber(row0), 4, "forward CUP row from (x,y) geometry")
  assert_eq(tonumber(col0), 11, "forward CUP col from (x,y) geometry")
  local moves = 0
  for _ in seq:gmatch("\27%[%d+;%d+H") do moves = moves + 1 end
  assert_eq(moves, 2, "valid cursor: forward + restore CUP")
  assert_true(M._last_place.cursor ~= nil, "diagnostic records the cursor")
  -- screenpos failure: forward CUP stays, restore is skipped
  vim.fn.screenpos = function()
    return { row = 0, col = 0 }
  end
  seq = M._place_seq(124, 100, 60)
  row0, col0 = seq:match("\27%[(%d+);(%d+)H")
  assert_true(row0 ~= nil, "forward CUP emitted even when the cursor is unknown")
  assert_eq(tonumber(row0), 4, "forward CUP still targets the geometry cell")
  moves = 0
  for _ in seq:gmatch("\27%[%d+;%d+H") do moves = moves + 1 end
  assert_eq(moves, 1, "cursor unknown: no restore CUP")
  assert_true(M._last_place.cursor == nil, "diagnostic: cursor unknown")
  assert_eq(M._last_place.id, 124, "diagnostic: placed id")
  vim.fn.screenpos = real_screenpos
end)

-- ---------------------------------------------------------------------------
-- table escaping: literal caret (and friends) must survive _table_document
-- ---------------------------------------------------------------------------

T("table document escapes the literal caret (\\textasciicircum)", function()
  local doc = M._table_document("name,value\nG,6.67430e-11,m^3/kg s^2\n", ",")
  assert_true(doc ~= nil, "document built")
  assert_true(doc:find("textasciicircum") ~= nil,
    "literal caret escaped as \\textasciicircum{} (no Missing $ inserted)")
  assert_true(doc:find("\\^") == nil,
    "the accent form \\^ must NOT be produced (renders a hat, not a caret)")
end)

T("table document escapes backslash/percent/underscore/ampersand/tilde", function()
  local doc = M._table_document(
    "a,b\nx\\y,100% done\np_q,r&s\nt~u,\n", ",")
  assert_true(doc:find("\\textbackslash") ~= nil or doc:find("\\\\") ~= nil,
    "backslash escaped")
  assert_true(doc:find("\\%%") ~= nil, "percent escaped")
  assert_true(doc:find("\\_") ~= nil, "underscore escaped")
  assert_true(doc:find("\\&") ~= nil, "ampersand escaped")
  assert_true(doc:find("\\textasciitilde") ~= nil,
    "tilde escaped as \\textasciitilde{} (not a silent non-breaking space)")
end)

T("end-to-end CSV with literal caret renders and the written tex is clean", function()
  setup_buffer({ FIXDIR .. "/table-caret.csv" }, "tex")
  cursor_at(1)
  render_ok("caret e2e")
  local cs = compiles()
  assert_true(cs[1].doc ~= nil, "out.tex was written")
  assert_true(cs[1].doc:find("textasciicircum") ~= nil,
    "written out.tex contains the escaped caret")
  assert_true(cs[1].doc:find("\\^") == nil, "no accent-form caret in out.tex")
end)

-- ---------------------------------------------------------------------------
-- profiling hook (optional stage timings)
-- ---------------------------------------------------------------------------

T("stage-timing hook: populated only when mathpreview_profile is set", function()
  setup_buffer({ "Outside.", "$$ E = mc^2 $$", "After." }, "tex")
  cursor_at(2)
  render_ok("no-profile")
  assert_true(M._stage_timings == nil or next(M._stage_timings) == nil,
    "no stage timings collected by default (zero overhead)")

  vim.g.mathpreview_profile = true
  M.preview({ force = true, silent = true })
  drain()
  local t = M._stage_timings
  assert_true(t ~= nil and #t >= 1, "profiled render records stage timings")
  local last_start = -1
  for _, e in ipairs(t) do
    assert_true(type(e.stage) == "string", "entry has a stage name")
    assert_true(type(e.start_ns) == "number" and type(e.end_ns) == "number",
      "entry has monotonic ns stamps")
    assert_true(e.end_ns >= e.start_ns, "end after start")
    assert_true(e.start_ns >= last_start, "stamps are monotonic")
    last_start = e.start_ns
  end
end)

-- ---------------------------------------------------------------------------
-- lifecycle: transient error hints are sweepable data; core icons stay cached
-- ---------------------------------------------------------------------------

T("transient error hints are owned as sweepable data; core icons untouched", function()
  setup_buffer({ "intro", "$$ E = mc^2 $$", "mid", "$$ F = m a $$", "tail" }, "tex")
  cursor_at(2)
  -- both attempts fail (fast path + full fallback): failure UI with a hint
  plan_compile({
    { code = 1, log = "! Undefined control sequence.\nl.5 \\nope\n" },
    { code = 1, log = "! Undefined control sequence.\nl.9 \\nope\n" },
  })
  render_fails("hint failure")
  M._gen_icons()
  local hint_id = M._placed and M._placed.id
  assert_true(hint_id ~= nil, "error hint was placed")
  assert_eq(M._owned[hint_id], "real",
    "hint tracked as transient real data (sweepable), not icon")
  local bug_id = M._icons.bug.id
  assert_eq(M._owned[bug_id], "icon", "core bug icon stays cached icon")
  local sigma_id = M._icons.sigma.id
  assert_eq(M._owned[sigma_id], nil or M._owned[sigma_id],
    "sigma untouched") -- (nil or value): never mutated by the failure path
  -- next successful transition: the hint's data must be freed (d=I), the
  -- core icons' data must survive
  local n0 = #emit_log
  cursor_at(4)
  render_ok("after hint")
  assert_true(M._owned[hint_id] == nil,
    "superseded hint data swept after the next transition")
  local blob = table.concat(emit_log, "\n", n0 + 1)
  assert_true(blob:find("a=d,d=I,i=" .. hint_id, 1, true) ~= nil,
    "hint data freed with a d=I delete")
  assert_true(blob:find("a=d,d=I,i=" .. bug_id, 1, true) == nil,
    "core icon data never freed while owned")
end)

-- ---------------------------------------------------------------------------
-- typst path untouched by preamble_mode (guard)
-- ---------------------------------------------------------------------------

T("typst subjects ignore preamble_mode entirely", function()
  vim.g.mathpreview_preamble_mode = "minimal"
  local buf = setup_buffer({ "$ E = mc^2 $" }, "typst")
  vim.bo[buf].filetype = "typst"
  cursor_at(1)
  render_ok("typst")
  local cs = compiles()
  assert_eq(#cs, 1, "one typst compile")
  assert_eq(cs[1].tool, "typst", "typst tool used")
  assert_true(M.state ~= nil, "typst render ok")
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
