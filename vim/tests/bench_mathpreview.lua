-- bench_mathpreview.lua -- headless benchmark runner for mathpreview.lua.
--
-- Usage: nvim --clean -l bench_mathpreview.lua <spec.json>
--
-- Loads the module under test with dofile() (frozen baseline or any --module
-- candidate), runs in-process micro benchmarks with vim.uv.hrtime()
-- (monotonic, ns), and writes a JSON results blob to spec["out"].
--
-- Tests (selected via spec["tests"]):
--   make-docs  dump the exact LaTeX/typst documents the module builds
--   extract    M.subject() extraction timing per corpus fixture
--   doc        document construction timing per corpus fixture
--   emit       M.transmit() (base64 + chunking) on a real PNG
--   drain      write-queue drain proxy (chunked uv.fs_write to /dev/null)
--   preview    full M.preview() total-callback timing (real compile)
--   rerender   M.rerender() on the cached PDF (zoom path, no LaTeX)
--   cellquery  M._query_cell() CSI-16t round trip (needs a pty responder)
--
-- Never prints binary to stdout; all output goes into the results file.
-- Core benchmarks use M._cell_override so the CSI-16t child query is not
-- on the hot path (it is timed separately by the cellquery test).

local uv = vim.uv

local function fail(msg)
  local fh = io.open("/tmp/opencode/mp-bench-runner-error.txt", "w")
  if fh then
    fh:write(tostring(msg) .. "\n")
    fh:close()
  end
  io.stderr:write("BENCH_FAIL: " .. tostring(msg) .. "\n")
  os.exit(1)
end

local ok, err = pcall(function()
  local spec_path = arg and arg[1] or error("missing spec path argument")
  local fh = io.open(spec_path, "r") or error("cannot open spec " .. tostring(spec_path))
  local spec = vim.json.decode(fh:read("*a"))
  fh:close()

  local M = dofile(spec.module)

  -- apply arbitrary g: overrides (e.g. mathpreview_preamble_mode for a future
  -- optimized module) BEFORE anything reads them; the module reads gvars at
  -- call time, so this steers document construction in make-docs too
  if type(spec.gvars) == "table" then
    for k, v in pairs(spec.gvars) do
      vim.g[k] = v
    end
  end

  local function read_bytes(path)
    local f = io.open(path, "rb")
    if not f then
      return nil
    end
    local d = f:read("*a")
    f:close()
    return d
  end

  local function write_text(path, text)
    local f = io.open(path, "w")
    if not f then
      error("cannot write " .. tostring(path))
    end
    f:write(text)
    f:close()
  end

  local function stats(samples) -- ns -> ms
    local t = {}
    for i, v in ipairs(samples) do
      t[i] = v / 1e6
    end
    table.sort(t)
    return { min = t[1], max = t[#t], samples_ms = t }
  end

  -- put the fixture corpus into buffer 0 and park the cursor
  local function setup(entry)
    if entry.kind == "table" then
      -- subject() detects csv via the file path under the cursor
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { entry.path })
      vim.api.nvim_win_set_cursor(0, { 1, 2 })
      vim.bo.filetype = "tex"
    else
      local text = read_bytes(entry.path) or ""
      local lines = vim.split(text, "\n", { plain = true })
      -- drop a single trailing empty line produced by the final newline
      if lines[#lines] == "" then
        table.remove(lines)
      end
      vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
      vim.api.nvim_win_set_cursor(0, { entry.lnum, entry.col - 1 })
      vim.bo.filetype = entry.ft
    end
    return M.subject()
  end

  local out = { meta = { module = spec.module, tests = spec.tests } }

  -- ------------------------------------------------------------------ docs
  if vim.tbl_contains(spec.tests, "make-docs") then
    local docs = {}
    for _, entry in ipairs(spec.corpus) do
      local subj = setup(entry)
      if subj then
         local d = { kind = subj.kind, code_len = subj.code and #subj.code or nil }
         local selected = M._latex_profile and M._latex_profile(subj)
           or {engine = "xelatex", profile = "full"}
         d.selected_engine, d.selected_profile = selected.engine, selected.profile
         d.profile_setting_supported = M._latex_profile ~= nil
        if subj.kind == "latex" then
          local full = M._latex_document(subj.code, { tikz = subj.tikz })
          write_text(spec.workdir .. "/" .. entry.name .. ".full.tex", full)
          d.full_tex = entry.name .. ".full.tex"
          -- the potential minimal fallback the module does NOT have today:
          -- amsmath + amssymb only (same body, same class options)
          local classopts = subj.tikz and "preview,tikz" or "preview,varwidth"
          write_text(spec.workdir .. "/" .. entry.name .. ".min.tex", table.concat({
            "\\documentclass[" .. classopts .. "]{standalone}",
            "\\usepackage{amsmath}",
            "\\usepackage{amssymb}",
            "\\begin{document}",
            subj.code,
            "\\end{document}",
          }, "\n"))
          d.min_tex = entry.name .. ".min.tex"
          -- what the module's own "minimal" retry flag actually produces
          local min = M._latex_document(subj.code,
            { tikz = subj.tikz, minimal = true, profile = "minimal" })
          write_text(spec.workdir .. "/" .. entry.name .. ".module-min.tex", min)
          d.module_min_tex = entry.name .. ".module-min.tex"
          local actual = M._latex_document(subj.code,
            {tikz = subj.tikz, profile = selected.profile})
          write_text(spec.workdir .. "/" .. entry.name .. ".selected.tex", actual)
          d.selected_tex = entry.name .. ".selected.tex"
        elseif subj.kind == "table" then
          local doc = M._table_document(subj.text, subj.sep)
          write_text(spec.workdir .. "/" .. entry.name .. ".full.tex", doc)
          d.full_tex = entry.name .. ".full.tex"
          -- the table document already uses only amsmath: min == full
          write_text(spec.workdir .. "/" .. entry.name .. ".min.tex", doc)
          d.min_tex = entry.name .. ".min.tex"
        elseif subj.kind == "typst" then
          write_text(spec.workdir .. "/" .. entry.name .. ".full.typ", M._typst_document(subj.code))
          d.full_typ = entry.name .. ".full.typ"
        end
        docs[entry.name] = d
      else
        docs[entry.name] = { kind = nil, error = "subject() returned nil" }
      end
    end
    out.docs = docs
  end

  -- --------------------------------------------------------------- extract
  if vim.tbl_contains(spec.tests, "extract") then
    local res = {}
    for _, entry in ipairs(spec.corpus) do
      local subj = setup(entry)
      local kind = subj and subj.kind or "none"
      for _ = 1, 20 do
        M.subject()
      end
      local s = {}
      for i = 1, spec.iters.extract do
        local a = uv.hrtime()
        M.subject()
        s[i] = uv.hrtime() - a
      end
      res[entry.name] = { kind = kind, s = stats(s) }
    end
    out.extract = res
  end

  -- ------------------------------------------------------------------- doc
  if vim.tbl_contains(spec.tests, "doc") then
    local res = {}
    for _, entry in ipairs(spec.corpus) do
      local subj = setup(entry)
      if subj then
        local fn_doc, args
        if subj.kind == "latex" then
          fn_doc = function()
            M._latex_document(subj.code, { tikz = subj.tikz })
          end
        elseif subj.kind == "table" then
          fn_doc = function()
            M._table_document(subj.text, subj.sep)
          end
        elseif subj.kind == "typst" then
          fn_doc = function()
            M._typst_document(subj.code)
          end
        end
        if fn_doc then
          for _ = 1, 20 do
            fn_doc()
          end
          local s = {}
          for i = 1, spec.iters.doc do
            local a = uv.hrtime()
            fn_doc()
            s[i] = uv.hrtime() - a
          end
          res[entry.name] = { kind = subj.kind, s = stats(s) }
        end
      end
    end
    out.doc = res
  end

  -- ------------------------------------------------------------------ emit
  if vim.tbl_contains(spec.tests, "emit") then
    local png = read_bytes(spec.png_path)
    if not png then
      error("png not found: " .. tostring(spec.png_path))
    end
    for _ = 1, 3 do
      M.transmit(100, png)
    end
    local s = {}
    local enc_size, nchunks
    for i = 1, spec.iters.emit do
      local a = uv.hrtime()
      local seq = M.transmit(100, png)
      s[i] = uv.hrtime() - a
      if i == 1 then
        enc_size = #seq
        nchunks = select(2, seq:gsub("\27_G", ""))
      end
    end
    out.emit = {
      png_bytes = #png,
      encoded_bytes = enc_size,
      chunks = nchunks,
      s = stats(s),
    }
  end

  -- ----------------------------------------------------------------- drain
  -- PROXY: faithful copy of the module's raw_out()/write_step() queue logic
  -- writing to /dev/null instead of the tty.  Writes to /dev/null always
  -- complete fully, so the EAGAIN/defer_fn backpressure path of a real
  -- terminal is NOT exercised.  This measures the CPU-side cost of slicing
  -- a payload into 2048-byte chunks and the uv.fs_write calls.
  if vim.tbl_contains(spec.tests, "drain") then
    local png = read_bytes(spec.png_path)
    local fd = uv.fs_open("/dev/null", "w", 438)
    local function drain(data)
      local queue = {}
      local pos = 1
      while pos <= #data do
        queue[#queue + 1] = data:sub(pos, pos + 2048 - 1)
        pos = pos + 2048
      end
      while #queue > 0 do
        local s = queue[1]
        local okw, written = pcall(uv.fs_write, fd, s, -1)
        if okw and written == #s then
          table.remove(queue, 1)
        elseif okw and type(written) == "number" and written > 0 then
          queue[1] = s:sub(written + 1)
        else
          table.remove(queue, 1) -- give up (real module retries via defer_fn)
        end
      end
    end
    local seq = M.transmit(100, png)
    for _ = 1, 2 do
      drain(seq)
    end
    local s = {}
    for i = 1, spec.iters.drain do
      local a = uv.hrtime()
      drain(seq)
      s[i] = uv.hrtime() - a
    end
    uv.fs_close(fd)
    out.drain = { payload_bytes = #seq, s = stats(s), note = "proxy: /dev/null, no EAGAIN backpressure" }
  end

  -- --------------------------------------------------------------- preview
  if vim.tbl_contains(spec.tests, "preview") then
    M._cell_override = { 10, 20 } -- CSI-16t query timed separately
    -- Independent instrumentation of the REAL spawned commands. This works
    -- for the original module too; production timing hooks are not the oracle.
    local real_system, commands = vim.system, {}
    vim.system = function(cmd, opts, cb)
      local engine = cmd[1] == "env" and cmd[3] or cmd[1]
      local stage = "other"
      if engine == "xelatex" or engine == "pdflatex" or engine == "typst" then
        stage = "compile"
      elseif engine == "gs" then
        stage = vim.tbl_contains(cmd, "-sDEVICE=bbox") and "gs-bbox" or "gs-png"
      elseif engine == "convert" then
        stage = "composite"
      elseif engine == "node" or (type(cmd[2]) == "string"
          and cmd[2]:find("mathweb%.js$")) then
        stage = "web-render"
      elseif engine == "rsvg-convert" then
        stage = "rsvg"
      end
      local mark = { argv = vim.deepcopy(cmd), stage = stage, engine = engine,
        t_start = uv.hrtime() }
      commands[#commands + 1] = mark
      local start = uv.hrtime()
      return real_system(cmd, opts, function(result)
        mark.wall_ms, mark.code = (uv.hrtime() - start) / 1e6, result.code
        mark.t_done = uv.hrtime()
        cb(result)
      end)
    end
    local function compiler_count()
      local n = 0
      for _, c in ipairs(commands) do if c.stage == "compile" then n = n + 1 end end
      return n
    end
    -- the web renderer's "compiler": node (mathweb.js).  g:mathpreview_engine
    -- decides which of the two pipelines a fixture exercises; the assertions
    -- below accept either (tex compile or web node render).
    local function web_count()
      local n = 0
      for _, c in ipairs(commands) do if c.stage == "web-render" then n = n + 1 end end
      return n
    end
    local function log_error()
      local root = M._tmpdir_path
      if not root then return nil end
      local logs = vim.fn.glob(root .. "/r*/out.log", false, true)
      if #logs == 0 then logs = { root .. "/out.log" } end
      local errs = M._extract_log_error(logs[#logs])
      return errs and table.concat(errs, " | ") or nil
    end
    local res = {}
    for _, name in ipairs(spec.preview_fixtures) do
      local entry = nil
      for _, e in ipairs(spec.corpus) do
        if e.name == name then
          entry = e
        end
      end
      local runs = {}
      local last_ok = false
      -- explicit failure/state predicate: no hardcoded icon ids.  A run is a
      -- failure iff the bug icon (id recorded in the M._icons test hook, whatever
      -- the module's id scheme is) got shown and M.state stayed nil.
      local function bug_shown()
        local icons = M._icons
        return (icons and icons.bug and icons.bug.shown) == true
      end
      for run = 1, spec.iters.preview do
        M._emit = function() end
        M.clear()
        vim.g.mathpreview_cache_size = 0
        if M._clear_compile_cache then M._clear_compile_cache() end
        if M._clean_workdirs then M._clean_workdirs(nil) end
        M.zoom_set(2.0)
        setup(entry)
        commands = {}
        local emit_bytes, emit_calls, last_ns = 0, 0, nil
        -- re-arm icon retransmission via the M._icons test hook so a failure
        -- always re-shows the bug icon we can observe
        for _, ic in pairs(M._icons or {}) do
          ic.shown = false
        end
        M._emit = function(data)
          emit_bytes = emit_bytes + #data
          emit_calls = emit_calls + 1
          last_ns = uv.hrtime()
        end
        local t0 = uv.hrtime()
        M.preview({ silent = true })
        vim.wait(45000, function()
          return M.state ~= nil or bug_shown()
        end, 10)
        local t1 = uv.hrtime()
        local r = {
          ok = M.state ~= nil,
          wall_ms = (t1 - t0) / 1e6,
          emit_bytes = emit_bytes,
          emit_calls = emit_calls,
          emit_done_ms = last_ns and (last_ns - t0) / 1e6 or nil,
          commands = commands, compiler_count = compiler_count(),
          web_count = web_count(),
          zoom = M._cur_zoom(), first = run == 1, cache_size = 0,
          t0 = t0, t1 = t1,
        }
        assert(r.compiler_count >= 1 or r.web_count >= 1,
          "uncached preview did not invoke a compiler: " .. name)
        assert(r.zoom == 2, "uncached zoom drifted")
        last_ok = r.ok
        if r.ok then
          r.width, r.height = M.state.dw or M.state.w, M.state.dh or M.state.h
          -- same subject again: pure re-place path (no compile, no re-render)
          local p0 = uv.hrtime()
          M.preview({ silent = true })
          r.replace_ms = (uv.hrtime() - p0) / 1e6
          r.id = M.state.id
        else
          -- capture the module's own log-error extraction for the report
          r.log_error = log_error()
        end
        runs[run] = r
      end
      res[name] = runs

      -- rerender on the cached pdf (zoom path: gs + composite, no LaTeX); a
      -- web state has no pdf but its cached svg re-rasterizes the same way
      if last_ok and vim.tbl_contains(spec.tests, "rerender")
          and M.state and (M.state.pdf or M.state.svg) then
        if M.state.svg then
          -- the uncached loop above ran with cache_size = 0 (web cache
          -- disabled, node re-rendered every time); populate the web cache
          -- with ONE enabled-cache render so the rerender loop can measure
          -- the real "cached svg" path (node outside the measured runs)
          vim.g.mathpreview_cache_size = 8
          M.clear()
          M._clean_workdirs(nil)
          M._emit = function() end
          M.preview({ silent = true })
          vim.wait(45000, function()
            return M.state ~= nil or bug_shown()
          end, 10)
          commands = {}
          assert(M.state ~= nil and M.state.svg, "web cache warm-up render failed")
        end
        local rr = {}
        for run = 1, spec.iters.rerender do
          local prev_id = M.state.id
          M.zoom_set(2.25) -- same zoom and pixel budget for every fixture/run
          commands = {}
          local emit_bytes, last_ns = 0, nil
          local function bug_shown()
            local icons = M._icons
            return (icons and icons.bug and icons.bug.shown) == true
          end
          for _, ic in pairs(M._icons or {}) do
            ic.shown = false
          end
          M._emit = function(data)
            emit_bytes = emit_bytes + #data
            last_ns = uv.hrtime()
          end
          local t0 = uv.hrtime()
          M.rerender()
          vim.wait(45000, function()
            return (M.state ~= nil and M.state.id ~= prev_id) or bug_shown()
          end, 10)
          rr[run] = {
            ok = M.state ~= nil and M.state.id ~= prev_id,
            wall_ms = (uv.hrtime() - t0) / 1e6,
            emit_bytes = emit_bytes,
            emit_done_ms = last_ns and (last_ns - t0) / 1e6 or nil,
            commands = commands, compiler_count = compiler_count(),
            web_count = web_count(),
            zoom = M._cur_zoom(), first = run == 1,
            t0 = t0, t1 = t1,
            width = M.state and (M.state.dw or M.state.w),
            height = M.state and (M.state.dh or M.state.h),
          }
          assert(rr[run].compiler_count == 0, "cached rerender invoked a compiler: " .. name)
          assert(rr[run].web_count == 0, "cached rerender re-ran node: " .. name)
        end
        res[name .. "#rerender"] = rr
      end
    end
    vim.system = real_system
    out.preview = res
  end

  -- -------------------------------------------------------------- cellquery
  if vim.tbl_contains(spec.tests, "cellquery") then
    -- no _cell_override: the real child-process CSI-16t round trip
    -- (this nvim runs under a pty; the harness master answers the query)
    local direct = {}
    local result
    for i = 1, spec.iters.cellquery do
      local a = uv.hrtime()
      result = M._query_cell()
      direct[i] = uv.hrtime() - a
    end
    local cache = {}
    for i = 1, 100 do
      local a = uv.hrtime()
      M.cell_size()
      cache[i] = uv.hrtime() - a
    end
    out.cellquery = {
      result = result,
      direct_s = stats(direct),
      cache_hit_s = stats(cache),
      responded = spec.cellquery_respond ~= false,
    }
  end

  write_text(spec.out, vim.json.encode(out))
  io.write("BENCH_OK\n")
end)

if not ok then
  fail(err)
end
