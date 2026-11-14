#!/usr/bin/env python3
"""pty_mathpreview.py — stdlib-only real-terminal (pty) test harness.

Runs a *real* nvim TUI inside a private pty that this harness fully controls
(we are the terminal — never the user's terminal), drains its output
continuously, and answers terminal queries exactly like a well-behaved
terminating terminal:

* ``CSI 16 t``   -> cell size   ``CSI 6;23;12t``   (12x23 px cell)
* ``CSI 14 t``   -> screen size ``CSI 4;920;1680t`` (40 rows x 140 cols)
* ``CSI 18 t``   -> text area   ``CSI 8;40;140t``
* DA1/DA2/DA3, XTVERSION (``CSI > q``), DECRQM, ``CSI ? u`` (kitty keyboard),
  XTGETTCAP (DCS ``+q``), OSC 10/11 fg/bg queries, kitty graphics ``a=q``
* cursor position report (``CSI 6n``) from the tracked cursor

Responses are emitted in byte-stream order (they are generated while parsing
the output stream and written back in order).

Scenarios are executed by a small Lua *worker* loaded inside nvim via
``nvim -u NONE ... -c "lua dofile(worker)"`` — no RPC/pynvim involved.  The
parent drives the worker over a tiny file protocol (``cmd.json`` ->
``res-<id>.json``) and the worker records JSON observations under a unique
scratch dir under /tmp/opencode.  The worker loads the *real* module
(``lua/mathpreview.lua`` or the baseline revision) and calls its real
``M.setup()``, so autocmds, mappings and the whole async pipeline run for real;
the parent compares the worker's Lua-side state (M.state, geometry, ...) with
what the independent kitty decoder (kitty_terminal.KittyTerminal) decoded from
the actual terminal byte stream.

Modes:
* default   ``nvim -u NONE`` + root runtimepath + real ``M.setup()`` — focused.
* ``--full-config`` — boot the real init.lua instead (optional; user state
  directories are redirected to the scratch dir where possible).
* ``--zellij`` — run nvim inside a zellij session with a unique name
  (``mp-revision-<uuid>``); cleanup deletes ONLY that session.

This file is a test harness; it never contacts any remote server and never
touches credentials.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import pty
import shutil
import signal
import struct
import subprocess
import sys
import termios
import threading
import time
import traceback
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from kitty_terminal import (  # noqa: E402
    KittyTerminal,
    make_png,
    make_corrupt_png,
    CELL_W,
    CELL_H,
    COLS,
    ROWS,
)

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))  # .../vim
DEFAULT_MODULE = os.path.join(REPO, "lua", "mathpreview.lua")
BASELINE_MODULE = "/tmp/opencode/nvim-revision-baseline/mathpreview.lua"
SCRATCH_ROOT = "/tmp/opencode"

WORKER_LUA = r'''
-- pty_mathpreview test worker (loaded inside nvim via -c "lua dofile(...)")
-- Protocol: parent writes <scratch>/cmd.json = {"id":N,"step":name,"arg":{...}};
-- the worker deletes it, runs the step and writes <scratch>/res-N.json.
-- Free-form observations are appended as JSONL to <scratch>/results.jsonl.
local scratch = assert(os.getenv("MP_TEST_SCRATCH"), "MP_TEST_SCRATCH not set")
local modpath = assert(os.getenv("MP_TEST_MODULE"), "MP_TEST_MODULE not set")
local repo = os.getenv("MP_TEST_REPO") or ""

if repo ~= "" then
  vim.opt.rtp:prepend(repo)
end

local M = assert(dofile(modpath))
_G.MP = M

-- The 0.12-dev AppImage nvim splits into a TUI process (which holds the pty)
-- plus a detached --embed core where ALL Lua runs.  The module must work on
-- this architecture UNMODIFIED, so the worker does not touch its own stdio:
-- the core inherits the pty on fd 0/1/2 (subprocess stderr=slave), which is
-- exactly the module's designed fallback (no /dev/tty -> write to stdout).
-- We only RECORD the fd geometry as evidence; if output ever fails to reach
-- the terminal the /proc fd targets go into the diagnostics, they are not
-- papered over.
local function devtty_ok()
  local fh = io.open("/dev/tty", "r+")
  if fh then
    fh:close()
    return true
  end
  return false
end

local function fd_diag()
  local out = {}
  for _, fd in ipairs({ 0, 1, 2 }) do
    local f = io.popen("readlink /proc/self/fd/" .. fd .. " || echo closed", "r")
    out["fd" .. fd] = f and (f:read("*l") or "?") or "?"
    if f then f:close() end
  end
  local f = io.popen("awk '{print \"sess=\" $6 \" pgid=\" $5 \" tpgid=\" $8}' "
    .. "/proc/self/stat", "r")
  out.session = f and (f:read("*l") or "?") or "?"
  if f then f:close() end
  out.devtty_ok = devtty_ok()
  return out
end

local CMD = scratch .. "/cmd.json"
local RESULTS = scratch .. "/results.jsonl"

local function write_file(path, s)
  local f = assert(io.open(path, "w"))
  f:write(s)
  f:close()
end

local function append_record(t)
  t = t or {}
  t.t_ms = math.floor(vim.uv.hrtime() / 1e6)
  local f = io.open(RESULTS, "a")
  if f then
    f:write(vim.json.encode(t) .. "\n")
    f:close()
  end
end

-- Synthetic test buffer.  Line numbers are part of the scenario ABI:
--   1 % mathpreview pty test
--   2 mpfix.png        small valid png  (upscale path, no external cmd)
--   3 big.png          large png        (convert downscale -> pending render)
--   4 bad.png          corrupt png      (failure path)
--   5 $$ E = mc^2 $$   display math
--   6 $ \alpha \beta $ inline math
--   7 \begin{equation} env math (lines 7..9)
--   8   x + y = z
--   9 \end{equation}
--  10 $ \thiscommanddoesnotexist $  invalid latex (real runs only)
local LINES = {
  "% mathpreview pty test",
  "mpfix.png",
  "big.png",
  "bad.png",
  "$$ E = mc^2 $$",
  "$ \\alpha \\beta $",
  "\\begin{equation}",
  "  x + y = z",
  "\\end{equation}",
  "$ \\thiscommanddoesnotexist $",
}

local buf = nil

-- raster subjects reference bare filenames which <cfile> resolves against
-- nvim's cwd (the scratch dir); the fixtures live in scratch/fixtures/,
-- so stage copies of them at the root once.
local function stage_fixtures()
  for _, name in ipairs({ "mpfix.png", "big.png", "bad.png", "tiny.png" }) do
    local src = scratch .. "/fixtures/" .. name
    local dst = scratch .. "/" .. name
    if not vim.uv.fs_stat(dst) and vim.uv.fs_stat(src) then
      local rd = io.open(src, "rb")
      if rd then
        local data = rd:read("*a")
        rd:close()
        local wr = assert(io.open(dst, "wb"))
        wr:write(data)
        wr:close()
      end
    end
  end
end

local function ensure_buf()
  stage_fixtures()
  if buf then return end
  vim.cmd("enew!")
  buf = vim.api.nvim_get_current_buf()
  pcall(vim.api.nvim_buf_set_name, buf, "mp-test.tex")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, LINES)
  vim.bo[buf].filetype = "tex"
  vim.bo[buf].buftype = ""
end

local function icons_snapshot()
  local ic = M._icons or {}
  local out = {}
  for _, k in ipairs({ "hour", "bug", "sigma" }) do
    local v = ic[k]
    if v then
      out[k] = { id = v.id, w = v.w, h = v.h, shown = v.shown }
    end
  end
  return out
end

local function owned_map()
  -- string-keyed: numeric table keys would be re-encoded as a json array
  local out = {}
  for id, k in pairs(M._owned or {}) do
    out[tostring(id)] = k
  end
  return out
end

local function listdir_all(root)
  local out = {}
  local function walk(dir, prefix)
    local scandir = vim.uv.fs_scandir(dir)
    if not scandir then return end
    while true do
      local name, t = vim.uv.fs_scandir_next(scandir)
      if not name then break end
      local rel = prefix and (prefix .. "/" .. name) or name
      if t == "directory" then
        walk(dir .. "/" .. name, rel)
      else
        out[#out + 1] = rel
      end
    end
  end
  walk(root, nil)
  table.sort(out)
  return out
end

local function state_snapshot()
  local st = M.state
  if not st then
    return nil
  end
  return {
    id = st.id, w = st.w, h = st.h, dw = st.dw, dh = st.dh,
    cols = st.cols, rows = st.rows, mode = st.mode, key = st.key,
    center = st.center, kind = st.kind, nw = st.nw, nh = st.nh,
    win = st.win and { unpack(st.win) } or nil,
    pdf = st.pdf,
    svg = st.svg,
    web = st.web,
    pdf_exists = (st.pdf and vim.fn.filereadable(st.pdf) == 1) or nil,
  }
end

local function geometry()
  local pos = vim.api.nvim_win_get_position(0)
  local sp = vim.fn.screenpos(0, vim.fn.line("."), vim.fn.col("."))
  return {
    win_pos = { pos[1], pos[2] },                      -- {row, col} as used by the module
    win_wh = { vim.api.nvim_win_get_width(0), vim.api.nvim_win_get_height(0) },
    win_px = { M._window_px() },                       -- {x, y, w, h} pixels
    screenpos = { sp.row, sp.col },
    cursor = { vim.fn.line("."), vim.fn.col(".") },
    cell = M.cell_size(),
  }
end

local function delete_all()
  -- the public wrapper was refactored away in-flight; fall back to the
  -- raw frame so the harness keeps working across the lifecycle edits
  if M.kitty_delete_all then
    M.kitty_delete_all()
  else
    M._emit("\27_Ga=d,d=A,q=1\27\\")
  end
end

-- SYNTHETIC invalid frame (decoder guard): the current module emits valid
-- delete frames (a=d,d=i with an explicit p= placement id), so this step
-- intentionally emits a=p,d=A to prove the decoder rejects spec violations
-- without state change.
local function delete_placements()
  if M.kitty_delete_placements then
    M.kitty_delete_placements()
  else
    M._emit("\27_Ga=p,d=A,q=1\27\\")
  end
end

local steps = {}

steps.start = function()
  return { fds = fd_diag() }
end

steps.init = function(a)
  a = a or {}
  ensure_buf()
  -- cell_override: the module's documented test hook.  cell_override=false
  -- exercises native tty metadata, then the real CSI fallback when metadata
  -- is omitted. Neither path replaces or mutates Neovim's file descriptors.
  if a.cell_override == false then
    M._cell_override = nil
  elseif a.cell_override ~= nil then
    M._cell_override = a.cell_override
  end
  if a.line then
    vim.api.nvim_win_set_cursor(0, { a.line, a.col or 0 })
  end
  if a.updatetime then
    vim.o.updatetime = a.updatetime
  end
  local ok_setup, err_setup = pcall(function() M.setup() end)
  local cs = M.cell_size()
  return {
    fds = fd_diag(),
    devtty_ok = devtty_ok(),
    cell_size = cs,
    cell_source = M._cell_source,
    setup_ok = ok_setup,
    setup_err = ok_setup and nil or tostring(err_setup),
    ui_count = #vim.api.nvim_list_uis(),
    geometry = geometry(),
    icons = icons_snapshot(),
  }
end

steps.geometry = function()
  return geometry()
end

steps.checkpoint = function()
  return {
    state = state_snapshot(),
    visible = M._visible, idle = M._idle, corner = M._corner, seq = M._seq,
    owned = owned_map(),
    placed = M._placed and M._placed.id or nil,
    pending = M._pending and { mode = M._pending.mode, seq = M._pending.seq }
      or nil,
    active_jobs = M._job_count and M._job_count() or nil,
    cell = M.cell_size(),
    cell_source = M._cell_source,
    icons = icons_snapshot(),
    tmpdir = M._tmpdir_path,
    tmpdir_files = M._tmpdir_path and listdir_all(M._tmpdir_path) or {},
    q_raw = M._q_raw,
    zoom = M._cur_zoom(),
    geometry = geometry(),
  }
end

steps.gvar = function(a)
  vim.g["mathpreview_" .. a.name] = a.value
  return true
end

steps.preview = function(a)
  a = a or {}
  ensure_buf()
  if a.line then
    vim.api.nvim_win_set_cursor(0, { a.line, a.col or 0 })
  end
  M.preview({
    mode = a.mode or "corner",
    force = a.force and true or false,
    silent = a.silent ~= false,
  })
  return true
end

-- deterministic "clear while pending render" probe: start a render and clear
-- in the same synchronous block, before the render callback can run.
steps.preview_and_clear = function(a)
  a = a or {}
  ensure_buf()
  if a.line then
    vim.api.nvim_win_set_cursor(0, { a.line, a.col or 0 })
  end
  M.preview({ mode = a.mode or "corner", force = true, silent = true })
  -- a render still in flight has no state yet, only a pending request
  local had_state = M.state ~= nil or M._pending ~= nil
  M.clear()
  append_record({ kind = "preview_and_clear",
                  had_state = had_state,
                  had_pending = M._pending ~= nil })
  return { had_state = had_state }
end

steps.move = function(a)
  ensure_buf()
  vim.api.nvim_win_set_cursor(0, { a.line, a.col or 0 })
  return true
end

steps.autocmd = function(a)
  vim.cmd("doautocmd " .. a.name)
  return true
end

steps.clear = function()
  M.clear()
  return true
end

steps.cycle = function()
  M.cycle()
  return true
end

steps.zoom = function(a)
  return M.zoom_set(a.z)
end

-- zoom re-render of the live state (user zoom path: M.rerender re-renders
-- from the cached pdf/svg without any compile)
steps.zoomrerender = function()
  M.rerender()
  return true
end

steps.transmit = function(a)
  local f = assert(io.open(a.png, "rb"))
  local data = f:read("*a")
  f:close()
  M._emit(M.transmit(a.id, data))
  return { bytes = #data }
end

steps.place_seq = function(a)
  M._emit(M._place_seq(a.id, a.x, a.y, a.cols, a.rows))
  return true
end

steps.delete_all = function()
  delete_all()
  return true
end

-- SYNTHETIC invalid frame (decoder guard, see delete_placements above)
steps.delete_placements = function()
  delete_placements()
  return true
end

steps.delete_image = function(a)
  local sel = a.upper and "I" or "i"
  M._emit(string.format("\27_Ga=d,d=%s,i=%d,q=1\27\\", sel, a.id))
  return true
end

steps.emit_raw = function(a)
  M._emit("\27_G" .. a.params .. ";" .. (a.payload or "") .. "\27\\")
  return true
end

steps.split = function(a)
  a = a or {}
  if a.dir == "below" then
    vim.cmd("belowright split")
  else
    vim.cmd("vsplit")
  end
  return true
end

steps.only = function()
  vim.cmd("only")
  return true
end

steps.quit = function()
  vim.cmd("qa!")
  return true
end

steps.probe_tty = function()
  -- diagnostics for the CSI 16t child-query handshake
  local function capture(cmd)
    local f = io.popen(cmd .. " 2>&1", "r")
    local out = f:read("*a") or ""
    f:close()
    return out
  end
  -- these run IN the core (no io.popen)
  local core_io_open = select(1, pcall(io.open, "/dev/tty", "r+"))
  local uv_probe = {}
  for _, spec in ipairs({ { "w", 438 }, { "r+", 438 }, { "a", 438 } }) do
    local ok, fd, err = pcall(vim.uv.fs_open, "/dev/tty", spec[1], spec[2])
    uv_probe[spec[1]] = ok and tostring(fd) .. ":" .. tostring(err) or ("ERR " .. tostring(fd))
    if ok and type(fd) == "number" then
      local okw, werr = pcall(vim.uv.fs_write, fd, "PROBE")
      uv_probe[spec[1] .. "_write"] = okw and "ok" or ("ERR " .. tostring(werr))
      pcall(vim.uv.fs_close, fd)
    end
  end
  return {
    lua_pid = vim.fn.getpid(),
    core_io_open = core_io_open and "ok" or "fail",
    uv_probe = uv_probe,
    tty = capture("tty"),
    self_stat = capture("awk '{print \"sess=\" $6 \" pgid=\" $5 \" tpgid=\" $8}' /proc/self/stat"),
    ppid_stat = capture("awk '{print \"sess=\" $6 \" pgid=\" $5 \" tpgid=\" $8}' /proc/$PPID/stat"),
    fd0 = capture("readlink /proc/self/fd/0 || echo closed"),
    fd2 = capture("readlink /proc/self/fd/2 || echo closed"),
    isatty = capture("test -t 0 && echo yes || echo no"),
    procs = capture("ps -o sid,pgid,tpgid,comm --forest | head -12"),
    write_rc = capture('printf "\\033[16t" >/dev/tty; echo rc=$?'),
    full_q = capture('printf "\\033[16t" >/dev/tty; '
      .. 'timeout --foreground 0.6 dd bs=64 count=1 2>/dev/null </dev/tty '
      .. '| od -An -tu1; echo done'),
  }
end

local function poll()
  local f = io.open(CMD, "r")
  if not f then
    return
  end
  local txt = f:read("*a")
  f:close()
  os.remove(CMD)
  local ok_cmd, cmd = pcall(vim.json.decode, txt)
  if not ok_cmd or type(cmd) ~= "table" or cmd.step == nil then
    pcall(write_file, scratch .. "/res-bad.json",
      vim.json.encode({ ok = false, err = "bad cmd json" }))
    return
  end
  local res = { ok = true, step = cmd.step, id = cmd.id }
  local fn = steps[cmd.step]
  if not fn then
    res.ok = false
    res.err = "no such step: " .. tostring(cmd.step)
  else
    local ok_step, val = pcall(fn, cmd.arg)
    if ok_step then
      res.value = val
    else
      res.ok = false
      res.err = tostring(val)
    end
  end
  pcall(write_file,
    scratch .. "/res-" .. tostring(cmd.id) .. ".json",
    vim.json.encode(res))
end

append_record({ kind = "worker_loaded", module = modpath })
local timer = vim.uv.new_timer()
timer:start(30, 30, vim.schedule_wrap(poll))
append_record({ kind = "started" })
'''


class HarnessError(Exception):
    pass


class HarnessTimeout(HarnessError):
    pass


class Harness:
    """One private pty running one nvim with the mathpreview worker."""

    def __init__(self, module=DEFAULT_MODULE, rows=ROWS, cols=COLS,
                 cell=(CELL_W, CELL_H), full_config=False, zellij=False,
                 keep=False, scratch=None, step_timeout=30.0, verbose=False,
                 cell_override=(CELL_W, CELL_H), answer_cell_query=True,
                 pixel_size=True):
        self.module = module
        self.rows = rows
        self.cols = cols
        self.cell = tuple(cell)
        self.full_config = full_config
        self.zellij = zellij
        self.keep = keep
        self.step_timeout = step_timeout
        self.verbose = verbose
        self.cell_override = (list(cell_override)
                              if cell_override is not None else None)
        # False => the fake terminal deliberately withholds CSI 16t answers
        # (for testing the module's documented fallback; used by the muted
        # cell-query scenario)
        self.answer_cell_query = answer_cell_query
        self.pixel_size = pixel_size
        self.session_name = "mp-revision-" + uuid.uuid4().hex[:12]
        self.scratch = scratch or os.path.join(
            SCRATCH_ROOT, "mp-pty-" + uuid.uuid4().hex[:12])
        self.term = KittyTerminal(cell_w=self.cell[0], cell_h=self.cell[1],
                                  cols=self.cols, rows=self.rows,
                                  mute_cell_query=not answer_cell_query)
        self.proc = None
        self.master = None
        self._reader = None
        self._running = False
        self._reader_exc = None
        self.cmd_id = 0
        self._results_cache = []

    # -- lifecycle -----------------------------------------------------------

    def start(self, timeout=20.0):
        os.makedirs(self.scratch, exist_ok=True)
        self._write_fixtures()
        self._write_worker()
        argv, env = self._build_argv_env()
        self.raw_log_path = os.path.join(self.scratch, "terminal-output.raw")
        self._raw_log = open(self.raw_log_path, "wb")

        master, slave = pty.openpty()
        ws = struct.pack("HHHH", self.rows, self.cols,
                         self.cols * self.cell[0] if self.pixel_size else 0,
                         self.rows * self.cell[1] if self.pixel_size else 0)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, ws)
        self.master = master

        def child_setup():
            os.setsid()
            try:
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)
            except OSError as exc:
                try:
                    with open(os.path.join(SCRATCH_ROOT,
                                           "mp-ctty-fail-%s.txt"
                                           % self.session_name), "w") as f:
                        f.write(repr(exc))
                except OSError:
                    pass

        # Real terminals have BOTH stdout and stderr on the tty: stderr=slave
        # (not a log file) is what makes the environment faithful.  This also
        # matters for nvim's AppImage split: the TUI process holds the pty,
        # and the detached --embed core inherits the TUI's fds — with stderr
        # on the pty the core's module output reaches the terminal and the
        # io.popen query children (printf >&2) speak to the fake terminal.
        # Diagnostics go into the raw output buffer via fd_diag(), not into
        # a separate log file.
        try:
            self.proc = subprocess.Popen(
                argv, stdin=slave, stdout=slave, stderr=slave,
                cwd=self.scratch, env=env, preexec_fn=child_setup)
        finally:
            os.close(slave)

        self._running = True
        self._reader = threading.Thread(target=self._reader_loop, daemon=True)
        self._reader.start()
        self.wait_for(
            lambda: self._has_record("started"),
            timeout, "worker started (nvim TUI up, worker control loop armed)")

    def stop(self):
        self._running = False
        if self.zellij:
            # delete ONLY our own uniquely named session, never others
            subprocess.run(["zellij", "delete-session", self.session_name,
                            "--force"],
                           stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=15)
        if self.proc is not None:
            try:
                self.step("quit", timeout=5)
            except Exception:
                pass
            # The AppImage nvim splits into a detached --embed core in its
            # own session: kill the whole descendant tree, not just the pg.
            tree = self._descendants(self.proc.pid)
            for pid in tree:
                try:
                    os.kill(pid, signal.SIGTERM)
                except (ProcessLookupError, PermissionError):
                    pass
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            time.sleep(0.2)
            for pid in tree + [self.proc.pid]:
                try:
                    os.kill(pid, 0)
                    os.kill(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        if self._reader is not None:
            self._reader.join(timeout=3)
        if self.master is not None:
            try:
                os.close(self.master)
            except OSError:
                pass
        try:
            self._raw_log.close()
        except Exception:
            pass
        if not self.keep:
            # scratch dir is a uniquely-named dir under /tmp/opencode
            shutil.rmtree(self.scratch, ignore_errors=True)

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *exc):
        self.stop()

    # -- setup files ----------------------------------------------------------

    def _write_fixtures(self):
        self.fixtures = {}
        fx = os.path.join(self.scratch, "fixtures")
        os.makedirs(fx, exist_ok=True)
        self.fixtures["small"] = os.path.join(fx, "mpfix.png")
        self.fixtures["big"] = os.path.join(fx, "big.png")
        self.fixtures["bad"] = os.path.join(fx, "bad.png")
        self.fixtures["tiny"] = os.path.join(fx, "tiny.png")
        with open(self.fixtures["small"], "wb") as f:
            f.write(make_png(30, 30))
        with open(self.fixtures["big"], "wb") as f:
            f.write(make_png(900, 900))
        with open(self.fixtures["bad"], "wb") as f:
            # NB: corrupt the SIGNATURE, not the CRC — the module's own
            # png_dims only parses IHDR dims, so a CRC-broken PNG would
            # still take the success path.  A broken signature makes
            # png_dims fail -> identify fails -> the failure path.
            f.write(make_corrupt_png(make_png(20, 20), "sig"))
        with open(self.fixtures["tiny"], "wb") as f:
            f.write(make_png(200, 200))

    def _write_worker(self):
        with open(os.path.join(self.scratch, "worker.lua"), "w") as f:
            f.write(WORKER_LUA)

    def _build_argv_env(self):
        env = dict(os.environ)
        # isolate all user state we can isolate without breaking the test
        for var in ("XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
                    "XDG_CONFIG_HOME"):
            env[var] = os.path.join(self.scratch, "xdg", var.lower())
            os.makedirs(env[var], exist_ok=True)
        if self.full_config:
            # the real init.lua needs the real plugin data dir
            env["XDG_DATA_HOME"] = os.environ.get("XDG_DATA_HOME",
                                                  os.path.expanduser("~/.local/share"))
        env["MP_TEST_SCRATCH"] = self.scratch
        env["MP_TEST_MODULE"] = self.module
        env["MP_TEST_REPO"] = REPO
        env.setdefault("TERM", "xterm-256color")
        env["NVIM_APPNAME"] = "mp-pty-test"
        if self.zellij:
            # never let the harness's own zellij context (if any) leak in:
            # attach must create OUR unique session, not target the user's
            for var in list(env):
                if var.startswith("ZELLIJ"):
                    env.pop(var)

        worker = os.path.join(self.scratch, "worker.lua")
        if self.zellij:
            # zellij 0.40+ changed the meaning of `zellij --session NAME
            # --layout FILE`: it now ADDS the layout as a tab to an EXISTING
            # session and fails with "Session ... not found" for a fresh
            # name.  `attach --create` both creates the uniquely named
            # session and runs nvim as its initial command (--close-on-exit
            # keeps the exit semantics the old layout's close_on_exit had).
            argv = ["zellij", "attach", "--create", self.session_name,
                    "--close-on-exit", "--",
                    "nvim", "-u", "NONE", "-N", "-n", "--noplugin",
                    "-c", "lua dofile('%s')" % worker]
        elif self.full_config:
            argv = ["nvim", "-u", os.path.join(REPO, "init.lua"), "-n",
                    "--noplugin", "-c", "lua dofile('%s')" % worker]
        else:
            argv = ["nvim", "-u", "NONE", "-N", "-n", "--noplugin",
                    "-c", "lua dofile('%s')" % worker]
        return argv, env

    # -- pty pump ---------------------------------------------------------------

    def _descendants(self, root):
        """All live descendant pids of root (AppImage nvim detaches its core
        into a new session, so process-group signals are not enough)."""
        kids = {}
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            try:
                with open("/proc/%s/stat" % entry) as f:
                    fields = f.read().rsplit(")", 1)[1].split()
                kids.setdefault(int(fields[1]), []).append(int(entry))
            except (OSError, IndexError, ValueError):
                continue
        out, stack = [], [root]
        while stack:
            for c in kids.pop(stack.pop(), []):
                out.append(c)
                stack.append(c)
        return out

    def _reader_loop(self):
        try:
            while self._running:
                try:
                    data = os.read(self.master, 65536)
                except OSError:
                    break
                if not data:
                    break
                self._raw_log.write(data)
                self._raw_log.flush()
                responses = self.term.feed(data)
                if responses:
                    self._write_master(responses)
        except Exception as exc:  # pragma: no cover — diagnostics only
            self._reader_exc = exc
        finally:
            self._running = False

    def _write_master(self, data: bytes):
        view = memoryview(data)
        while view:
            try:
                n = os.write(self.master, view)
            except OSError:
                return
            view = view[n:]

    def send_keys(self, keys: str):
        """Send real key bytes through the pty (real user input path)."""
        self._write_master(keys.encode())

    def set_size(self, rows=None, cols=None):
        """Resize the fake terminal (nvim gets SIGWINCH -> VimResized)."""
        rows = self.rows if rows is None else rows
        cols = self.cols if cols is None else cols
        self.rows, self.cols = rows, cols
        self.term.rows, self.term.cols = rows, cols
        ws = struct.pack("HHHH", rows, cols,
                         cols * self.cell[0] if self.pixel_size else 0,
                         rows * self.cell[1] if self.pixel_size else 0)
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, ws)

    # -- worker protocol ----------------------------------------------------------

    def step(self, name, arg=None, timeout=None):
        """Run one worker step and return its result value."""
        timeout = timeout or self.step_timeout
        self.cmd_id += 1
        cid = self.cmd_id
        res_path = os.path.join(self.scratch, "res-%d.json" % cid)
        cmd_tmp = os.path.join(self.scratch, "cmd.tmp")
        with open(cmd_tmp, "w") as f:
            json.dump({"id": cid, "step": name, "arg": arg or {}}, f)
        os.replace(cmd_tmp, os.path.join(self.scratch, "cmd.json"))
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if os.path.exists(res_path):
                try:
                    with open(res_path) as f:
                        res = json.load(f)
                except (ValueError, OSError):
                    res = None
                if res is not None:
                    if not res.get("ok"):
                        raise HarnessError(
                            "step %r failed: %s\n%s"
                            % (name, res.get("err"), self.diag()))
                    return res.get("value")
            if self.proc is not None and self.proc.poll() is not None:
                raise HarnessTimeout("nvim exited during step %r\n%s"
                                     % (name, self.diag()))
            time.sleep(0.005)
        raise HarnessTimeout("step %r timed out after %.1fs\n%s"
                             % (name, timeout, self.diag()))

    def wait_for(self, pred, timeout, desc):
        """Drain-milestone wait: poll the *continuously drained* decoder."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.proc is not None and self.proc.poll() is not None:
                raise HarnessTimeout("nvim exited while waiting: %s\n%s"
                                     % (desc, self.diag()))
            if pred():
                return True
            time.sleep(0.005)
        raise HarnessTimeout("timeout (%.1fs) waiting for: %s\n%s"
                             % (timeout, desc, self.diag()))

    def _has_record(self, kind):
        for rec in self.records():
            if rec.get("kind") == kind:
                return True
        return False

    def records(self):
        try:
            with open(os.path.join(self.scratch, "results.jsonl")) as f:
                lines = f.read().splitlines()
        except OSError:
            return self._results_cache
        out = []
        for line in lines:
            try:
                out.append(json.loads(line))
            except ValueError:
                pass
        self._results_cache = out
        return out

    # -- diagnostics -----------------------------------------------------------

    def diag(self):
        parts = ["--- harness diagnostics (scratch=%s)" % self.scratch]
        parts.append("proc alive: %s" % (self.proc and self.proc.poll() is None))
        if self._reader_exc:
            parts.append("reader exc: %r" % self._reader_exc)
        parts.append(self.term.dump())
        try:
            recs = self.records()[-6:]
            if recs:
                parts.append("recent worker records:")
                for r in recs:
                    parts.append("  %s" % json.dumps(r)[:300])
        except Exception:
            pass
        return "\n".join(parts)


# ---------------------------------------------------------------------------
# standalone smoke run:  python3 pty_mathpreview.py [--module PATH]
# ---------------------------------------------------------------------------

def smoke(module=DEFAULT_MODULE, keep=False):
    h = Harness(module=module, keep=keep)
    ok = True
    try:
        h.start()
        # 100 s updatetime: CursorHold must NOT fire during the smoke — it
        # is a synthetic lifecycle check, not an auto-preview test
        init = h.step("init", {"line": 2, "updatetime": 100000,
                               "cell_override": h.cell_override})
        print("cell_size:", init.get("cell_size"))
        print("setup_ok:", init.get("setup_ok"), init.get("setup_err"))
        print("core fds:", json.dumps(init.get("fds")))
        print("geometry:", json.dumps(init.get("geometry")))

        # synthetic lifecycle through the module's real emit path
        png = h.fixtures["small"]
        h.step("transmit", {"id": 201, "png": png})
        h.step("place_seq", {"id": 201, "x": 240, "y": 115})
        h.step("delete_placements")     # SYNTHETIC invalid a=p,d=A frame
        h.step("place_seq", {"id": 201, "x": 60, "y": 46})
        h.step("delete_image", {"id": 201})

        # lowercase d=i frees the placements but RETAINS the image data
        # (kitty spec); only uppercase d=I frees the data too.
        def settled():
            return h.term.count_visible() == 0 and len(h.term.placements) == 0
        h.wait_for(settled, 10, "decoder drained to zero visible placements")

        if 201 not in h.term.images:
            print("*** FAIL: lowercase d=i must retain image data")
            ok = False
        print("images:", {i: h.term.image_dims(i) for i in h.term.images})
        print("placements:", h.term.placements_list())
        print("max_visible:", h.term.max_visible)
        print("errors:", h.term.errors)
        bug = any("d=A" in e or "d selector" in e for e in h.term.errors)
        print("\nsynthetic invalid a=p,d=A rejected by decoder:", bool(bug))
        # The a=p,d=A frame is emitted synthetically by the worker's
        # delete_placements step; the current module emits valid deletes
        # (a=d,d=i/I with an explicit p=).  The rejection therefore guards
        # the DECODER's semantics, not the module's.
        print(h.term.dump())
    except Exception:
        traceback.print_exc()
        ok = False
    finally:
        h.stop()
    print("scratch kept:", h.scratch)
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--module", default=DEFAULT_MODULE)
    ap.add_argument("--baseline", action="store_true",
                    help="use /tmp/opencode/nvim-revision-baseline/mathpreview.lua")
    ap.add_argument("--keep", action="store_true", help="keep scratch dir")
    args = ap.parse_args()
    module = BASELINE_MODULE if args.baseline else args.module
    sys.exit(0 if smoke(module=module, keep=args.keep) else 1)


if __name__ == "__main__":
    main()
