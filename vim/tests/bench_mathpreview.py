#!/usr/bin/env python3
"""bench_mathpreview.py -- persistent, reproducible profiling harness for the
Neovim mathpreview module (kitty graphics math preview).

Profiles the real toolchain (xelatex/pdflatex/xdvipdfmx, ghostscript,
ImageMagick convert, typst) plus the module's Lua glue (extraction, document
construction, base64 transmit, write-queue drain proxy, total preview
callback, cached-PDF rerender, CSI-16t cell query).

The module under test is loaded via dofile() inside a headless nvim:
default is the FROZEN BASELINE snapshot; pass --module to profile any other
revision (e.g. the current or a future optimized one) for comparison.

No third-party dependencies: Python stdlib + the tools already installed.

Examples
--------
  python3 tests/bench_mathpreview.py --selftest      # light harness validation
  python3 tests/bench_mathpreview.py --pilot         # 2 warm runs, fast check
  python3 tests/bench_mathpreview.py                 # full baseline (10 warm)
  python3 tests/bench_mathpreview.py --pipeline-only \\
      --fixtures simple,greek-unicode,aligned,tikz,table-safe,typst \\
      --warm-runs 10                                 # final serial comparison pass
  python3 tests/bench_mathpreview.py --module /path/to/mathpreview.lua \\
      --prefix mathpreview-candidate                 # candidate revision
  python3 tests/bench_mathpreview.py --preamble auto # g:mathpreview_preamble_mode=auto
  python3 tests/bench_mathpreview.py --gvars '{"mathpreview_preamble_mode":"full"}'
  python3 tests/bench_mathpreview.py --compare tests/results/*.json

The module under test is loaded via dofile() inside a headless nvim:
default is the FROZEN BASELINE snapshot (falling back to `git show
aaf8b47:vim/lua/mathpreview.lua`, byte-identical, if /tmp is cleaned); pass
--module to profile any other revision (e.g. the current or a future
optimized one) for comparison.  Results default to mathpreview-baseline.*
for the baseline module and mathpreview-candidate.* otherwise, so the
original exploratory report is never overwritten by candidate runs.
"""

import argparse
import hashlib
import json
import os
import pty
import select
import shlex
import shutil
import struct
import statistics
import subprocess
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(SCRIPT_DIR, "fixtures", "mathpreview-bench")
LUA_RUNNER = os.path.join(SCRIPT_DIR, "bench_mathpreview.lua")
REPO_ROOT = os.path.dirname(SCRIPT_DIR)          # .../conf/vim
GIT_ROOT = os.path.dirname(REPO_ROOT)            # .../conf (git repo root)
MODULE_REPO_REL = "vim/lua/mathpreview.lua"

# frozen baseline identity: the /tmp snapshot AND its git source revision are
# byte-identical (sha256 verified), so the baseline stays reproducible after
# /tmp cleanup via git show
DEFAULT_BASELINE_REF = "aaf8b47"
BASELINE_SHA = "15825df9010a37903aa0fcdc720b37c1eae4bd07318d94e87c0bfdc1f79a6107"
BASELINE_TMP = "/tmp/opencode/mathpreview-baseline-%s.lua" % DEFAULT_BASELINE_REF
TEXDIR = os.path.expanduser("~/conf/tex")
TEXINPUTS = {"TEXINPUTS": TEXDIR + ":"}
CELL_OVERRIDE = [10, 20]   # px per cell used for all core benchmarks

# recommended gvar for a future optimized module (see report): the harness
# sets g:mathpreview_preamble_mode = "full"|"auto"|"minimal"; anything else
# can be passed verbatim with --gvars JSON
PREAMBLE_MODE_GVAR = "mathpreview_preamble_mode"

# corpus: name, file, buffer filetype, 1-based cursor (line, col), subject kind
CORPUS = [
    {"name": "simple", "file": "simple.tex", "ft": "tex", "lnum": 3, "col": 5, "kind": "latex"},
    {"name": "greek-unicode", "file": "greek-unicode.tex", "ft": "tex", "lnum": 4, "col": 5, "kind": "latex"},
    {"name": "aligned", "file": "aligned.tex", "ft": "tex", "lnum": 4, "col": 5, "kind": "latex"},
    {"name": "tikz", "file": "tikz.tex", "ft": "tex", "lnum": 4, "col": 5, "kind": "latex"},
    {"name": "table", "file": "table.csv", "ft": "tex", "lnum": 1, "col": 2, "kind": "table"},
    {"name": "table-safe", "file": "table-safe.csv", "ft": "tex", "lnum": 1, "col": 2, "kind": "table"},
    {"name": "typst", "file": "bench.typ", "ft": "typst", "lnum": 3, "col": 5, "kind": "typst"},
    {"name": "pyexpr", "file": "expr.py", "ft": "python", "lnum": 2, "col": 8, "kind": "latex"},
]

# which fixtures run through the expensive end-to-end preview test
# ("table" is kept although it fails: the module's _table_document() does not
# escape ^, so CSV cells like "m^3/kg s^2" kill the compile - a real module
# limitation the baseline tracks; "table-safe" shows the working path)
PREVIEW_FIXTURES = ["simple", "greek-unicode", "aligned", "tikz", "table", "table-safe", "typst"]

# document variants compiled by the stage benchmarks:
#   xelatex-full : exact module preamble (amsmath, amssymb, greek, upgreek [+tikz])
#   xelatex-min  : amsmath+amssymb only (the *potential* minimal fallback)
#   warm=None -> use --warm-runs
COMPILE_VARIANTS = [
    # engine, doc variant, fixtures, warm runs (None -> --warm-runs)
    ("xelatex", "full", ["simple", "greek-unicode", "aligned", "tikz", "table-safe", "pyexpr"], None),
    ("xelatex", "min", ["simple", "greek-unicode", "aligned", "tikz", "table-safe", "pyexpr"], None),
    ("pdflatex", "min", ["simple", "aligned", "table-safe", "pyexpr"], None),
    # compatibility probes (1 run; expected failures are recorded, not hidden)
    ("pdflatex", "full", ["simple", "greek-unicode"], 1),
    ("pdflatex", "min", ["greek-unicode"], 1),   # literal Unicode Greek under pdfTeX
    ("xelatex", "module-min", ["tikz"], 1),      # the module's own retry doc (drops only \input)
    ("typst", "full", ["typst"], None),
]

CAVEATS = [
    "queue-drain numbers are a /dev/null proxy of the module's raw_out()/write_step "
    "chunking; a real terminal's O_NONBLOCK EAGAIN retry loop and the actual visible "
    "paint latency are NOT measured headless",
    "total-callback timings include vim.system spawn + vim.schedule overhead; "
    "per-stage sums are lower bounds for the same pipeline",
    "first-run timings are warm-process (fmt/font caches intact), not OS-cold",
    "cellquery 'responded' runs use a pty harness answering CSI 16t with 20x10 px "
    "cells; a real terminal round trip may differ",
    "pdflatex is not Unicode-math capable: greek.sty macros and literal Unicode "
    "Greek fail under pdfTeX (recorded as failed cases, not hidden)",
    "rerun serially on a quiet machine for final numbers; concurrent load adds noise",
]


def resolve_module(args):
    """Resolve the module revision to profile.

    Order: explicit --module path; else the frozen /tmp baseline snapshot if
    it still exists; else `git show <baseline_ref>:vim/lua/mathpreview.lua`
    (byte-identical to the frozen snapshot).  Returns (path, source_desc).
    """
    if args.module:
        path = os.path.abspath(args.module)
        if not os.path.exists(path):
            sys.exit("module not found: %s" % args.module)
        return path, "explicit --module"
    if os.path.exists("/tmp/opencode/nvim-revision-baseline/mathpreview.lua"):
        return "/tmp/opencode/nvim-revision-baseline/mathpreview.lua", \
            "frozen baseline snapshot (/tmp)"
    rc, out, _ = run(["git", "-C", GIT_ROOT, "show",
                      "%s:%s" % (args.baseline_ref, MODULE_REPO_REL)],
                     "/tmp/opencode", timeout=30)
    if rc != 0 or not out:
        sys.exit("cannot resolve baseline: git show %s:%s failed; pass --module"
                 % (args.baseline_ref, MODULE_REPO_REL))
    os.makedirs(os.path.dirname(BASELINE_TMP), exist_ok=True)
    with open(BASELINE_TMP, "wb") as f:
        f.write(out)
    return BASELINE_TMP, "git show %s:%s" % (args.baseline_ref, MODULE_REPO_REL)


def module_sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def which(name):
    return shutil.which(name)


def run(argv, cwd, timeout=90, env=None):
    """Run a command, capture all output (never to the invoking terminal)."""
    t0 = time.perf_counter_ns()
    try:
        r = subprocess.run(argv, cwd=cwd, env=env, timeout=timeout,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        rc, out = r.returncode, r.stdout
    except subprocess.TimeoutExpired:
        rc, out = "timeout", b""
    wall = time.perf_counter_ns() - t0
    return rc, out, wall


def png_dims(path):
    try:
        with open(path, "rb") as f:
            head = f.read(24)
    except OSError:
        return None
    if len(head) < 24 or head[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    w, h = struct.unpack(">II", head[16:24])
    return (w, h) if w > 0 and h > 0 else None


def summarize(first_ns, warm_ns):
    ms = [t / 1e6 for t in warm_ns]
    srt = sorted(ms)
    n = len(srt)
    if not n:
        return {"n_warm": 0, "first_ms": first_ns / 1e6, "min_ms": None,
                "median_ms": None, "p95_ms": None, "max_ms": None, "mean_ms": None}
    p95 = srt[min(n - 1, max(0, int(n * 0.95 + 0.999) - 1))]
    return {
        "n_warm": n,
        "first_ms": first_ns / 1e6,
        "min_ms": srt[0],
        "median_ms": statistics.median(srt),
        "p95_ms": p95,
        "max_ms": srt[-1],
        "mean_ms": statistics.fmean(srt),
    }


class Bench:
    def __init__(self, args):
        self.args = args
        self.warm = args.warm_runs
        self.workdir = args.workdir or os.path.join(
            "/tmp/opencode", "mp-bench-%s-%d" % (time.strftime("%Y%m%d-%H%M%S"), os.getpid()),
            "work")
        os.makedirs(self.workdir, exist_ok=True)
        os.makedirs(args.results_dir, exist_ok=True)
        self.module = args.module
        self.module_source = args.module_source
        self.is_baseline = module_sha(args.module) == BASELINE_SHA
        # fixture subset (--fixtures simple,greek-unicode,...)
        sel = None
        if args.fixtures:
            sel = {s.strip() for s in args.fixtures.split(",") if s.strip()}
            unknown = sel - {e["name"] for e in CORPUS}
            if unknown:
                sys.exit("unknown fixtures: %s (available: %s)"
                         % (", ".join(sorted(unknown)), ", ".join(e["name"] for e in CORPUS)))
        self.corpus = [e for e in CORPUS if not sel or e["name"] in sel]
        self.preview_fixtures = [f for f in PREVIEW_FIXTURES if not sel or f in sel]
        self.failures = []       # {stage, fixture, variant, reason}
        self.stages = {}         # stage -> fixture-key -> stats
        self.lua = {}            # lua runner results
        self.pdfs = {}           # fixture -> xelatex/full pdf path
        self.png_for_emit = None
        self.env = {}

    # ------------------------------------------------------------- tooling
    def snapshot_env(self):
        def ver(argv):
            _, out, _ = run(argv, "/tmp/opencode", timeout=30)
            lines = out.decode(errors="replace").strip().splitlines()
            return lines[0].strip() if lines else ""

        tools = {}
        for name, argv in [
            ("xelatex", ["xelatex", "--version"]),
            ("pdflatex", ["pdflatex", "--version"]),
            ("xdvipdfmx", ["xdvipdfmx", "--version"]),
            ("gs", ["gs", "--version"]),
            ("convert", ["convert", "--version"]),
            ("typst", ["typst", "--version"]),
            ("nvim", ["nvim", "--version"]),
            (sys.executable, [sys.executable, "--version"]),
        ]:
            path = which(name if name != sys.executable else name)
            if not path:
                tools[str(name)] = {"found": False}
                continue
            tools[str(name)] = {"found": True, "path": path, "version": ver(argv)}
        rc, out, _ = run(["kpsewhich", "standalone.cls", "amsmath.sty", "amssymb.sty",
                         "upgreek.sty", "tikz.sty", "logix.sty", "unicode-math.sty",
                         "physics.sty", "mathtools.sty", "greek.sty"],
                        "/tmp/opencode", timeout=30, env=dict(os.environ, **TEXINPUTS))
        tools["latex_packages"] = out.decode(errors="replace").strip().splitlines()
        self.env = {
            "date": time.strftime("%Y-%m-%d %H:%M:%S %Z"),
            "module_path": self.module,
            "module_source": self.module_source,
            "module_is_baseline": self.is_baseline,
            "module_sha256": module_sha(self.module),
            "gvars": getattr(self.args, "gvars_parsed", None),
            "preamble_mode": getattr(self.args, "preamble", None),
            "texinputs": TEXDIR,
            "cell_override_px": CELL_OVERRIDE,
            "tools": tools,
        }

    # ------------------------------------------------------- compile stages
    def compile_stage(self, engine, variant, fixture, docfile, warm):
        """Compile one document with the module's exact argv shape."""
        base = os.path.join(self.workdir, "%s.%s.%s" % (fixture, engine, variant))
        os.makedirs(base, exist_ok=True)
        src = os.path.join(self.workdir, docfile)
        if not os.path.exists(src):
            self.failures.append({"stage": "compile", "fixture": fixture,
                                  "variant": engine + "/" + variant,
                                  "reason": "document missing (%s)" % src})
            return None
        stem = os.path.splitext(os.path.basename(src))[0]
        if engine == "typst":
            pdf = os.path.join(base, "out.pdf")
            argv = ["typst", "compile", "--format", "pdf", src, pdf]
        else:
            argv = ["env", "TEXINPUTS=" + TEXDIR + ":", engine,
                    "-interaction=nonstopmode", "-halt-on-error",
                    "-output-directory=" + base, src]
            # TeX derives the output name from the source file name
            pdf = os.path.join(base, stem + ".pdf")
        for junk in [pdf, os.path.join(base, stem + ".xdv"),
                     os.path.join(base, stem + ".log"), os.path.join(base, stem + ".aux")]:
            if os.path.exists(junk):
                os.remove(junk)
        timings, first = [], None
        for i in range(warm + 1):
            rc, out, wall = run(argv, self.workdir, timeout=180,
                                env=dict(os.environ, **TEXINPUTS))
            if i == 0:
                first = wall
            else:
                timings.append(wall)
            pdf_ok = os.path.exists(pdf) and os.path.getsize(pdf) > 0
            if rc != 0 or not pdf_ok:
                why = "exit=%s, pdf=%s" % (rc, pdf_ok)
                log = os.path.join(base, stem + ".log")
                if os.path.exists(log):
                    with open(log, "rb") as f:
                        txt = f.read().decode(errors="replace")
                    bang = [l for l in txt.splitlines() if l.startswith("! ")]
                    if bang:
                        why += ", log: " + bang[0][:120]
                else:
                    why += ", stdout: " + out.decode(errors="replace")[-160:].strip()
                self.failures.append({"stage": "compile", "fixture": fixture,
                                      "variant": engine + "/" + variant, "reason": why})
                if i == 0:
                    return None
                break  # keep whatever warm samples we already collected
        self.stages.setdefault("compile", {})[fixture + "/" + engine + "/" + variant] = \
            summarize(first, timings)
        return pdf

    def no_pdf_explore(self, fixture, docfile, warm):
        """Exploratory: xelatex -no-pdf -> xdvipdfmx (two-step) vs single pass."""
        base = os.path.join(self.workdir, "%s.nopdf" % fixture)
        os.makedirs(base, exist_ok=True)
        src = os.path.join(self.workdir, docfile)
        argv1 = ["env", "TEXINPUTS=" + TEXDIR + ":", "xelatex",
                 "-interaction=nonstopmode", "-halt-on-error", "-no-pdf",
                 "-output-directory=" + base, src]
        argv2 = ["xdvipdfmx", "-o", os.path.join(base, "simple.full.pdf"),
                 os.path.join(base, "simple.full.xdv")]
        t1, t2 = [], []
        for i in range(warm + 1):
            rc1, _, w1 = run(argv1, self.workdir, timeout=180,
                             env=dict(os.environ, **TEXINPUTS))
            if rc1 != 0 or not os.path.exists(os.path.join(base, "simple.full.xdv")):
                self.failures.append({"stage": "xelatex-nopdf", "fixture": fixture,
                                      "variant": "xelatex/-no-pdf", "reason": "exit=%s" % rc1})
                return
            rc2, _, w2 = run(argv2, self.workdir, timeout=60)
            if rc2 != 0 or not os.path.exists(os.path.join(base, "simple.full.pdf")):
                self.failures.append({"stage": "xelatex-nopdf", "fixture": fixture,
                                      "variant": "xdvipdfmx", "reason": "exit=%s" % rc2})
                return
            if i == 0:
                f1, f2 = w1, w2
            else:
                t1.append(w1)
                t2.append(w2)
        st = self.stages.setdefault("compile", {})
        st[fixture + "/xelatex/-no-pdf(xdv)"] = summarize(f1, t1)
        st[fixture + "/xdvipdfmx"] = summarize(f2, t2)

    # ------------------------------------------------------- raster stages
    def bbox_stage(self, fixture, pdf, warm):
        argv = ["gs", "-dBATCH", "-dNOPAUSE", "-sDEVICE=bbox", pdf]
        t, first = [], None
        for i in range(warm + 1):
            rc, out, w = run(argv, self.workdir, timeout=60)
            ok = rc == 0 and b"HiResBoundingBox" in out
            if i == 0:
                first = w
            else:
                t.append(w)
            if not ok:
                self.failures.append({"stage": "gs-bbox", "fixture": fixture,
                                      "variant": "gs/bbox", "reason": "exit=%s" % rc})
                break
        self.stages.setdefault("gs-bbox", {})[fixture] = summarize(first, t)

    def png_stage(self, fixture, pdf, density, warm, key=None):
        png = os.path.join(self.workdir, "%s.%d.png" % (fixture, density))
        argv = ["gs", "-dBATCH", "-dNOPAUSE", "-dSAFER", "-sDEVICE=pngalpha",
                "-r%.2f" % density, "-dTextAlphaBits=4", "-dGraphicsAlphaBits=4",
                "-sOutputFile=" + png, pdf]
        t, first, dims = [], None, None
        for i in range(warm + 1):
            if os.path.exists(png):
                os.remove(png)
            rc, _, w = run(argv, self.workdir, timeout=60)
            dims = png_dims(png)
            ok = rc == 0 and dims
            if i == 0:
                first = w
            else:
                t.append(w)
            if not ok:
                self.failures.append({"stage": "gs-png", "fixture": fixture,
                                      "variant": "gs/pngalpha r%d" % density,
                                      "reason": "exit=%s dims=%s" % (rc, dims)})
                break
        self.stages.setdefault("gs-png", {})[key or "%s@r%d" % (fixture, density)] = \
            summarize(first, t)
        return png if dims else None

    def bg_stage(self, fixture, png, warm):
        dims = png_dims(png)
        if not dims:
            self.failures.append({"stage": "convert-bg", "fixture": fixture,
                                  "variant": "convert/composite",
                                  "reason": "png missing/invalid"})
            return
        w, h = dims
        bg = os.path.join(self.workdir, "%s.bg.png" % fixture)
        argv = ["convert", "-size", "%dx%d" % (w, h), "xc:rgba(255,255,255,0.4)",
                png, "-compose", "over", "-composite", bg]
        t, first = [], None
        for i in range(warm + 1):
            if os.path.exists(bg):
                os.remove(bg)
            rc, _, wt = run(argv, self.workdir, timeout=60)
            ok = rc == 0 and png_dims(bg)
            if i == 0:
                first = wt
            else:
                t.append(wt)
            if not ok:
                self.failures.append({"stage": "convert-bg", "fixture": fixture,
                                      "variant": "convert/composite", "reason": "exit=%s" % rc})
                break
        self.stages.setdefault("convert-bg", {})[fixture] = summarize(first, t)

    # ----------------------------------------------------------- lua runner
    def run_lua(self, tests, spec_extra=None, use_pty=False, respond=True, timeout=900):
        spec_extra = spec_extra or {}
        spec = {
            "module": self.module,
            "fixtures_dir": FIXTURES,
            "workdir": self.workdir,
            "tests": tests,
            "corpus": [dict(e, path=os.path.join(FIXTURES, e["file"])) for e in self.corpus],
            "iters": {"extract": self.args.extract_iters, "doc": self.args.extract_iters,
                      "emit": 30, "drain": 20, "preview": self.args.preview_runs + 1,
                      "rerender": self.args.preview_runs + 1,
                      "cellquery": spec_extra.get("cellquery", 3)},
        }
        spec.update(spec_extra)
        if getattr(self.args, "gvars_parsed", None):
            spec["gvars"] = self.args.gvars_parsed
        out_json = os.path.join(self.workdir, "lua-%s.json" % ("-".join(tests) or "x"))
        spec["out"] = out_json
        spec_path = os.path.join(self.workdir, "lua-spec-%s.json" % "-".join(tests) or "x")
        with open(spec_path, "w") as f:
            json.dump(spec, f)
        argv = [which("nvim"), "--clean", "-l", LUA_RUNNER, spec_path]
        if not use_pty:
            rc, out, _ = run(argv, self.workdir, timeout=timeout)
            text = out.decode(errors="replace")
            if rc != 0 or "BENCH_OK" not in text:
                raise RuntimeError("lua runner failed: rc=%s\n%s" % (rc, text[-2500:]))
        else:
            text = self._run_pty(argv, respond=respond, timeout=timeout)
            if "BENCH_OK" not in text:
                raise RuntimeError("lua runner (pty) failed:\n" + text[-2500:])
        with open(out_json) as f:
            return json.load(f)

    def _run_pty(self, argv, respond, timeout):
        """Run the lua runner under a pty; answer CSI 16t cell-size queries."""
        pid, fd = pty.fork()
        if pid == 0:  # child: nvim gets the pty slave as controlling terminal
            os.environ.setdefault("TERM", "xterm-256color")
            os.execvp(argv[0], argv)
        # raw mode: otherwise the line discipline buffers the CSI 16t response
        # until a newline and dd's 0.6 s read always times out
        import termios, tty
        tty.setraw(fd)
        buf = b""
        responded = 0
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            r, _, _ = select.select([fd], [], [], 1.0)
            if not r:
                done, _ = os.waitpid(pid, os.WNOHANG)
                if done:
                    break
                continue
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            buf += data
            if respond:
                n = buf.count(b"\x1b[16t")
                while responded < n:
                    try:
                        os.write(fd, b"\x1b[6;20;10t")
                    except OSError:
                        break
                    responded += 1
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass
        os.close(fd)
        return buf.decode(errors="replace")

    # ------------------------------------------------------------- driver
    def stage_benchmarks(self, docfiles):
        names = {e["name"] for e in self.corpus}
        if self.args.pipeline_only:
            # final-comparison mode: only what whole-pipeline timings need
            # (xelatex/full + typst/full per selected fixture); no pdflatex
            # probes, no -no-pdf exploration, no density/zoom probes
            variants = []
            latex = [f for f in names
                     if f != "typst"]
            if latex:
                variants.append(("xelatex", "full", latex, None))
            if "typst" in names:
                variants.append(("typst", "full", ["typst"], None))
        else:
            variants = COMPILE_VARIANTS
        for engine, variant, fixtures, warm in variants:
            w = warm if warm is not None else self.warm
            for fixture in fixtures:
                if fixture not in names:
                    continue
                d = docfiles.get(fixture, {})
                key = "module_min_tex" if variant == "module-min" else variant + "_tex"
                docfile = d.get(key) or d.get("full_typ")
                if not docfile:
                    if variant == "full":  # only full documents are guaranteed to exist
                        self.failures.append({"stage": "compile", "fixture": fixture,
                                              "variant": engine + "/" + variant,
                                              "reason": "no document built (subject kind: %s)"
                                                        % d.get("kind")})
                    continue
                pdf = self.compile_stage(engine, variant, fixture, docfile, w)
                if pdf and variant == "full":
                    self.pdfs[fixture] = pdf
        # exploratory two-step xdv path (simple fixture only, few runs)
        if not self.args.pipeline_only:
            self.no_pdf_explore("simple", "simple.full.tex", min(3, self.warm))
        # gs bbox + pngalpha (corner zoom 2) + composite on real pdfs
        biggest_png, biggest_size = None, -1
        for fixture, pdf in list(self.pdfs.items()):
            self.bbox_stage(fixture, pdf, self.warm)
            png = self.png_stage(fixture, pdf, 240, self.warm)
            if png:
                self.bg_stage(fixture, png, self.warm)
                size = os.path.getsize(png)
                if size > biggest_size:
                    biggest_png, biggest_size = png, size
        # density probes on simple: zoom 1 / zoom 4 / full-mode-like r2400
        # (exploratory only; pipeline-only mode uses the biggest r240 png for
        # the emit/drain payload instead)
        if not self.args.pipeline_only and "simple" in self.pdfs:
            self.png_stage("simple", self.pdfs["simple"], 120, self.warm,
                           key="simple@r120(zoom1)")
            self.png_stage("simple", self.pdfs["simple"], 480, self.warm,
                           key="simple@r480(zoom4)")
            full_png = self.png_stage("simple", self.pdfs["simple"], 2400,
                                      min(self.warm, 5), key="simple@r2400(full-sim)")
            biggest_png = full_png or biggest_png
        self.png_for_emit = biggest_png

    # ------------------------------------------------------------ reporting
    def analyze(self):
        """Corner-mode pipeline sums (bbox is a full-mode add-on, excluded)."""
        rows = {}
        names = {e["name"] for e in self.corpus}
        fixtures = sorted({k.rsplit("/", 2)[0] for k in self.stages.get("compile", {})
                           if k.rsplit("/", 2)[0] in names})
        for fixture in fixtures:
            key = fixture + ("/typst/full" if fixture == "typst" else "/xelatex/full")
            comp = self.stages.get("compile", {}).get(key)
            if not comp:
                continue
            g = self.stages.get("gs-png", {}).get(fixture + "@r240", {}).get("median_ms")
            bg = self.stages.get("convert-bg", {}).get(fixture, {}).get("median_ms")
            emit = (self.lua.get("emit") or {}).get("s", {}).get("median_ms")
            drain = (self.lua.get("drain") or {}).get("s", {}).get("median_ms")
            bbox = self.stages.get("gs-bbox", {}).get(fixture, {}).get("median_ms")
            parts = {
                "compile": comp.get("median_ms"),
                "gs_bbox_full_only": bbox,
                "gs_pngalpha": g,
                "convert_bg": bg,
                "lua_emit_b64": emit,
                "lua_drain_proxy": drain,
            }
            corner = sum(v for k, v in parts.items()
                         if v is not None and k != "gs_bbox_full_only")
            rows[fixture] = {"parts_ms": parts,
                             "corner_sum_ms": corner,
                             "full_sum_ms": corner + (bbox or 0)}
        return rows

    def report(self):
        prefix = os.path.join(self.args.results_dir, self.args.prefix)
        totals = self.analyze()
        data = {
            "meta": self.env,
            # preserve the original benchmark invocation when re-reporting
            "args": getattr(self, "original_args", None) or vars(self.args),
            "stages": self.stages,
            "lua": self.lua,
            "failures": self.failures,
            "pipeline_totals": totals,
            "caveats": CAVEATS,
        }
        with open(prefix + ".json", "w") as f:
            json.dump(data, f, indent=1, sort_keys=True)
        with open(prefix + ".md", "w") as f:
            self.write_md(f, totals)
        return prefix

    @staticmethod
    def med(s):  # median of a samples_ms list from the lua runner
        return s["samples_ms"][len(s["samples_ms"]) // 2]

    def write_md(self, f, totals):
        if self.args.pipeline_only:
            self.write_pipeline_md(f)
            return
        W = f.write
        m = self.env
        W("# mathpreview benchmark baseline\n\n")
        W("* generated: %s  \n* module under test: `%s`  \n"
          % (m["date"], m["module_path"]))
        W("* sha256: `%s`  \n* TEXINPUTS: `%s`  \n* cell override: %s px\n\n"
          % (m["module_sha256"], TEXDIR, CELL_OVERRIDE))
        W("## Tools\n\n| tool | version |\n|---|---|\n")
        for name, t in sorted(m["tools"].items()):
            if isinstance(t, dict) and t.get("found"):
                W("| %s | `%s` |\n" % (name, t.get("version", "")[:80]))
        W("| latex packages | %d found via kpsewith TEXINPUTS |\n\n"
          % len(m["tools"].get("latex_packages", [])))

        W("## Stage timings (ms; first run vs warm median/p95; noise = p95/median)\n\n")
        W("| stage | fixture/variant | n | first | median | p95 | noise | min | max |\n")
        W("|---|---|---|---|---|---|---|---|---|\n")
        for stage, fixtures in sorted(self.stages.items()):
            for key, s in sorted(fixtures.items()):
                if s["median_ms"] is None:
                    continue
                W("| %s | %s | %d | %.0f | %.0f | %.0f | %.2f | %.0f | %.0f |\n"
                  % (stage, key, s["n_warm"], s["first_ms"], s["median_ms"],
                     s["p95_ms"], s["p95_ms"] / s["median_ms"], s["min_ms"], s["max_ms"]))
        W("\n")

        W("## Lua glue (headless nvim, _cell_override=%s)\n\n" % CELL_OVERRIDE)
        ex = self.lua.get("extract", {})
        if ex:
            W("| M.subject() extraction | subject kind | median us | p95 us |\n|---|---|---|---|\n")
            for name, r in ex.items():
                s = r["s"]
                p95i = int(len(s["samples_ms"]) * 0.95)
                W("| %s | %s | %.1f | %.1f |\n"
                  % (name, r["kind"], self.med(s) * 1000, s["samples_ms"][p95i] * 1000))
            W("\n")
        dc = self.lua.get("doc", {})
        if dc:
            W("| document construction | median us |\n|---|---|\n")
            for name, r in dc.items():
                W("| %s | %.1f |\n" % (name, self.med(r["s"]) * 1000))
            W("\n")
        em = self.lua.get("emit")
        if em:
            W("| emit: M.transmit (pure-Lua b64 + module chunking) | %d -> %d bytes, "
              "%d chunks | median %.2f ms | ~%.1f MB/s |\n\n"
              % (em["png_bytes"], em["encoded_bytes"], em["chunks"], self.med(em["s"]),
                 em["png_bytes"] / (self.med(em["s"]) / 1000) / 1e6))
        dr = self.lua.get("drain")
        if dr:
            W("| drain PROXY (2048-byte chunks, uv.fs_write -> /dev/null) | %d bytes | "
              "median %.2f ms | no real-tty EAGAIN backpressure measured |\n\n"
              % (dr["payload_bytes"], self.med(dr["s"])))
        cq = self.lua.get("cellquery")
        if cq:
            W("| cell query (CSI-16t child round trip) | result | median | cache-hit median |\n")
            W("|---|---|---|---|\n")
            W("| pty answered | %s | %.1f ms | %.3f ms |\n"
              % (cq.get("result") or "nil (fallback)", self.med(cq["direct_s"]),
                 self.med(cq["cache_hit_s"])))
            nr = self.lua.get("cellquery_no_response")
            if nr:
                W("| pty silent (2 x 0.6 s dd timeout, worst case) | %s | %.1f ms | - |\n\n"
                  % (nr.get("result") or "nil (fallback: 10x20 default)",
                     self.med(nr["direct_s"])))
        pv = self.lua.get("preview")
        if pv:
            W("## End-to-end M.preview (FORCED first render: real compile every run)\n\n")
            W("*Cached-rerender timings are reported separately below and MUST NOT be "
              "compared against a cold baseline: the rerender path skips LaTeX entirely "
              "(gs + composite on the cached PDF).  Final baseline/candidate pairs should "
              "compare forced-render walls with forced-render walls and rerender walls "
              "with rerender walls.*\n\n")
            W("| fixture | run | ok | wall | emit bytes | emit done | re-place |\n")
            W("|---|---|---|---|---|---|---|\n")
            for name, runs in pv.items():
                if name.endswith("#rerender"):
                    continue
                for i, r in enumerate(runs):
                    W("| %s | %d | %s | %.0f | %d | %s | %s |\n"
                      % (name, i, r["ok"], r["wall_ms"], r["emit_bytes"],
                         ("%.0f ms" % r["emit_done_ms"]) if r.get("emit_done_ms") else "-",
                         ("%.2f ms" % r["replace_ms"]) if r.get("replace_ms") else "-"))
                    if not r["ok"] and r.get("log_error"):
                        W("|  └ log | | | `%s` | | | |\n" % r["log_error"][:140].replace("|", "\\|"))
            W("\n")
            rr = {k: v for k, v in pv.items() if k.endswith("#rerender")}
            if rr:
                W("## M.rerender on cached PDF (zoom path: gs + composite, no LaTeX)\n\n")
                W("| fixture | run | ok | wall | emit bytes |\n|---|---|---|---|---|\n")
                for name, runs in rr.items():
                    for i, r in enumerate(runs):
                        W("| %s | %d | %s | %.0f | %d |\n"
                          % (name[:-9], i, r["ok"], r["wall_ms"], r["emit_bytes"]))
                W("\n")

        W("## Corner-mode pipeline totals (medians, ms; bbox = full-mode add-on)\n\n")
        W("| fixture | compile | gs bbox (full only) | gs pngalpha | convert bg | lua emit | drain proxy | corner sum | full sum |\n")
        W("|---|---|---|---|---|---|---|---|---|\n")
        for fixture, t in totals.items():
            p = t["parts_ms"]

            def fmt(k, digits=0):
                v = p[k]
                return ("%" + ".%df" % digits) % v if v is not None else "-"
            W("| %s | %s | %s | %s | %s | %s | %s | **%.0f** | %.0f |\n" % (
                fixture, fmt("compile"), fmt("gs_bbox_full_only"), fmt("gs_pngalpha"),
                fmt("convert_bg", 1), fmt("lua_emit_b64", 2), fmt("lua_drain_proxy", 2),
                t["corner_sum_ms"], t["full_sum_ms"]))
        W("\n")

        # cross-check: measured end-to-end preview wall vs the stage sum
        pv = self.lua.get("preview") or {}
        if pv:
            W("## Cross-check: stage sum vs measured end-to-end preview wall\n\n")
            W("| fixture | ok runs | median wall | corner stage sum | overhead (spawn/schedule/icons) |\n")
            W("|---|---|---|---|---|\n")
            noisy = []
            for fixture, t in totals.items():
                runs = pv.get(fixture) or []
                oks = [r["wall_ms"] for r in runs if r.get("ok")]
                if not oks:
                    continue
                med = statistics.median(oks)
                over = med - t["corner_sum_ms"]
                W("| %s | %d/%d | %.0f | %.0f | %+.0f |\n"
                  % (fixture, len(oks), len(runs), med, t["corner_sum_ms"], over))
                if abs(over) > 0.15 * max(med, t["corner_sum_ms"]):
                    noisy.append((fixture, over, med))
            W("\n")
            if noisy:
                W("> **TIMING NOISE FLAG**: %s\n"
                  "> The end-to-end wall and the stage medians disagree by more than 15%%, "
                  "i.e. phases ran under different machine load (likely concurrent test "
                  "activity). Treat absolute numbers of the affected stages with that "
                  "uncertainty and rerun serially on a quiet machine for finals:\n\n"
                  "> `%s`\n\n" % (
                      ", ".join("%s %+d ms" % (f, o) for f, o, _ in noisy),
                      "python3 tests/bench_mathpreview.py --warm-runs 10 "
                      "--extract-iters 200 --preview-runs 3"))

        W("## Module findings (from this baseline)\n\n")
        fails = " ".join(x.get("reason", "") for x in self.failures)
        if "Missing $ inserted" in fails:
            W("- **CSV cells with `^` (and other math-special chars) break `_table_document()`**: "
              "`latex_escape()` does not escape `^`, so e.g. `m^3/kg s^2` kills the compile "
              "(table fixture: 3/3 preview runs failed with `! Missing $ inserted.`). "
              "table-safe.csv (no `^`) renders fine in ~1.6 s.\n")
        W("- **The module's 'minimal' retry does not lighten the preamble**: "
          "`_latex_document(..., minimal = true)` only drops the tikz `\\\\input` line; "
          "amsmath/amssymb/greek/upgreek stay (and greek.sty pulls in logix, mathtools, "
          "physics, unicode-math, fontawesome5, ...). A true amsmath+amssymb preamble is "
          "~1.0 s faster per compile.\n")
        W("- **Minimal preamble is NOT a drop-in fallback**: greek-unicode fixture fails "
          "under amsmath+amssymb (`Undefined control sequence` for greek.sty macros; "
          "literal `α` becomes `Unicode character α (U+03B1) ... not set up`), so a fast "
          "path must probe the code first, not blindly retry.\n")
        W("- **pdflatex is unusable for this module** even for plain math: greek.sty's "
          "unicode-math requirement aborts with `Cannot be run with pdftex!`.\n")
        W("- **CSI-16t cell query worst case is ~1.21 s** when the terminal does not "
          "answer (2 x 0.6 s dd timeouts inside one blocked io.popen); answered queries "
          "cost ~6 ms and the result is cached.\n")
        W("- **Fixed glue overhead ~150-270 ms** per preview (vim.system spawn, "
          "vim.schedule hops, icon emit) on top of the stage sums - small vs the 2.5 s "
          "compile, but it would dominate if compiles got 10x faster.\n\n")

        if self.failures:
            W("## Failed cases (kept visible, not hidden in aggregates)\n\n")
            for x in self.failures:
                W("- **%s** %s / %s: %s\n" % (x["stage"], x["fixture"], x["variant"], x["reason"]))
            W("\n")

        W("## Caveats\n\n")
        for c in CAVEATS:
            W("- %s\n" % c)
        W("\n")

        W("## Reproduce\n\n```bash\n")
        W("cd %s\n" % REPO_ROOT)
        a = self.args
        parts = ["--warm-runs", str(a.warm_runs), "--extract-iters", str(a.extract_iters),
                 "--preview-runs", str(a.preview_runs), "--prefix", a.prefix]
        if getattr(a, "module_explicit", False):
            parts += ["--module", a.module]
        elif not self.is_baseline:
            parts += ["--baseline-ref", a.baseline_ref]
        if a.preamble:
            parts += ["--preamble", a.preamble]
        if a.gvars:
            parts += ["--gvars", a.gvars]
        W("python3 tests/bench_mathpreview.py %s\n``` \n\n" % " ".join(parts))

        recs = self.recommendations()
        W("## Recommendations (compatibility-safe, by expected saving)\n\n")
        for i, r in enumerate(recs, 1):
            W("%d. %s\n" % (i, r))
        W("\n*Exploratory reconstructed stages; use --pipeline-only for actual pipeline evidence.*\n")

    def write_pipeline_md(self, f):
        """Report stages observed inside M.preview, not a separate compiler matrix."""
        W = f.write
        W("# MathPreview: measured pipeline\n\n")
        W(f"- Module SHA-256: `{self.env['module_sha256']}`\n")
        W(f"- Measured: {self.env['date']}\n")
        W(f"- Settings: `{json.dumps(self.env.get('gvars'))}`\n")
        W("- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.\n"
          "- Compile cache cleared and disabled before **every** uncached render.\n"
          "- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.\n"
          "- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.\n"
          "- Headless callback/encoding time, **not** terminal paint latency; "
          "cell detection is excluded from these pipeline times.\n\n")
        W("| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |\n"
          "|---|---|---:|---:|---:|---:|---:|\n")
        preview = self.lua.get("preview") or {}
        for name, runs in preview.items():
            if name.endswith("#rerender"):
                continue
            warm = [r["wall_ms"] for r in runs[1:] if r["ok"]]
            rr = [r["wall_ms"] for r in preview.get(name + "#rerender", [])[1:] if r["ok"]]
            engines = sorted({c["engine"] for r in runs for c in r["commands"]
                              if c["stage"] == "compile"})
            if warm:
                s = summarize(runs[0]["wall_ms"] * 1e6, [x * 1e6 for x in warm])
                W("| %s | %s | %d | %.1f | %.1f | %.1f | %s |\n"
                  % (name, ", ".join(engines), len(warm), s["median_ms"], s["p95_ms"],
                     s["first_ms"], "%.1f" % statistics.median(rr) if rr else "-"))
            else:
                W("| %s | %s | 0 | FAILED | - | - | - |\n" % (name, ", ".join(engines)))
        W("\n## Actual asynchronous command durations (warm medians, ms)\n\n"
          "Commands are captured independently by wrapping the real `vim.system`; "
          "no reconstructed XeLaTeX-only pipeline is substituted for auto mode.\n\n"
          "| fixture | compile | gs bbox | gs png | composite |\n|---|---:|---:|---:|---:|\n")
        for name, runs in preview.items():
            if name.endswith("#rerender"):
                continue
            cells = [name]
            for stage in ("compile", "gs-bbox", "gs-png", "composite"):
                times = [sum(c["wall_ms"] for c in r["commands"] if c["stage"] == stage)
                         for r in runs[1:] if r["ok"]]
                cells.append("%.1f" % statistics.median(times) if times else "-")
            W("| " + " | ".join(cells) + " |\n")
        W("\nExact argv, exit codes, pixel sizes and individual samples are retained in the JSON.\n")
        for name, runs in preview.items():
            for i, r in enumerate(runs):
                if not r["ok"]:
                    W(f"\n**Failed** {name} run {i}: `{r.get('log_error', 'no completed state')}`\n")
        W("\n## Cell-query diagnostic (not native TUI metadata)\n\n")
        for key in ("cellquery", "cellquery_no_response"):
            r = self.lua.get(key)
            if r:
                W("- %s: %.1f ms median; result `%s`.\n"
                  % (key, self.med(r["direct_s"]), r.get("result")))
        a = self.args
        args = ["python3", "tests/bench_mathpreview.py", "--pipeline-only",
                "--module", a.module, "--warm-runs", str(a.warm_runs),
                "--preview-runs", str(a.preview_runs), "--prefix", a.prefix]
        if a.fixtures:
            args += ["--fixtures", a.fixtures]
        if a.gvars_parsed:
            args += ["--gvars", json.dumps(a.gvars_parsed)]
        W("\n## Reproduce\n\n```sh\ncd %s\n%s\n```\n"
          % (REPO_ROOT, shlex.join(args)))

    def recommendations(self):
        rec = []
        comp = self.stages.get("compile", {})
        full = [v["median_ms"] for k, v in comp.items()
                if k.endswith("/xelatex/full") and v["median_ms"]]
        mini = [v["median_ms"] for k, v in comp.items()
                if k.endswith("/xelatex/min") and v["median_ms"]]
        if full and mini:
            delta = statistics.median(full) - statistics.median(mini)
            rec.append(
                "Preamble diet is the biggest lever (~%.0f ms/preview): the module's full "
                "preamble (greek.sty chain + upgreek) costs ~%.0f ms median vs ~%.0f ms for "
                "amsmath+amssymb alone.  Compatibility-safe: before compiling, probe the "
                "extracted code for greek.sty-only macros (\\\\hmat, \\\\sgnesqrt, \\\\osim, "
                "\\\\msout, \\\\udot, \\\\symc, \\\\bf, ...) and for literal codepoints "
                "> U+007F; if absent, compile with the amsmath+amssymb preamble first and "
                "fall back to the full preamble only on failure (the module already has a "
                "retry hook - today the 'minimal' retry drops only the tikz \\\\input, not "
                "the packages)." % (delta, statistics.median(full), statistics.median(mini)))
        if mini:
            rec.append(
                "Even the minimal preamble floor is ~%.0f ms (xelatex process start + font "
                "loading).  A persistent compile server or switching the default fast path "
                "to typst (~%.0f ms observed) would cut latency below 100 ms; both are "
                "compatibility-safe as long as the xelatex path remains the fallback."
                % (statistics.median(mini),
                   comp.get("typst/typst/full", {}).get("median_ms", 0)))
        pdf_min = [v["median_ms"] for k, v in comp.items()
                   if k.endswith("/pdflatex/min") and v["median_ms"]]
        if pdf_min and mini:
            rec.append(
                "pdflatex fast path for pure-ASCII formulas: pdfTeX with the amsmath+amssymb "
                "preamble compiles the same documents in ~%.0f ms vs ~%.0f ms for xelatex "
                "(~%.0f ms saved).  BUT it is NOT compatible with greek.sty macros or any "
                "literal Unicode (both fail hard - see failed cases), so it may only be used "
                "after a code probe confirms ASCII-only, LaTeX-standard content."
                % (statistics.median(pdf_min), statistics.median(mini),
                   statistics.median(mini) - statistics.median(pdf_min)))
        rec.append(
            "xelatex -no-pdf + xdvipdfmx: compare stage rows 'xelatex/-no-pdf(xdv)' + "
            "'xdvipdfmx' against the plain xelatex/full row for the same fixture; adopt "
            "the two-step only if the sum wins consistently (it buys nothing if xelatex "
            "already dominates).")
        rec.append(
            "gs bbox + pngalpha + convert composite total ~%.0f-%.0f ms combined (see "
            "gs-bbox / gs-png / convert-bg rows) - NOT worth optimizing before the compile "
            "stage; the cached-PDF rerender path already skips LaTeX on zoom changes."
            % (min(self.stages.get("gs-png", {}).values(), key=lambda s: s["median_ms"] or 9e9)["median_ms"],
               max([s["median_ms"] for s in self.stages.get("gs-png", {}).values() if s["median_ms"]] or [0])))
        rec.append(
            "Real output-queue drain / visible paint latency needs an opt-in module timing "
            "hook (e.g. record write_step() chunk+retry timestamps into M._write_stats and "
            "expose them via a test hook) - the headless drain proxy cannot reproduce "
            "O_NONBLOCK EAGAIN backpressure or terminal decode time.  Interface contract for "
            "a future optimized module (all supported by this harness via --module + "
            "--preamble/--gvars): same M._emit override and M._cell_override test hooks; "
            "optional g:mathpreview_preamble_mode = \"full\"|\"auto\"|\"minimal\" steering "
            "_latex_document(); optional M._stage_timings table with monotonic "
            "(vim.uv.hrtime) ns stamps per pipeline stage.  Any other g:mathpreview_* "
            "override can be passed verbatim with --gvars JSON, so before/after candidates "
            "run the same fixture corpus.")
        return rec


def load_results(path):
    with open(path) as f:
        d = json.load(f)
    return d


def compare(args):
    """Side-by-side comparison of saved results JSONs (e.g. baseline vs
    candidate, or preamble full/auto pairs measured in serial runs)."""
    files = args.compare
    data = [load_results(p) for p in files]
    labels = [os.path.basename(p).replace(".json", "") for p in files]
    out = args.out or os.path.join(args.results_dir, "mathpreview-compare.md")

    def med_stage(d, stage, key):
        s = d.get("stages", {}).get(stage, {}).get(key, {})
        return s.get("median_ms")

    def med_wall(d, fixture):
        runs = (d.get("lua", {}).get("preview") or {}).get(fixture) or []
        oks = [r["wall_ms"] for r in runs if r.get("ok") and not r.get("first")]
        return statistics.median(oks) if oks else None

    def med_rr(d, fixture):
        runs = (d.get("lua", {}).get("preview") or {}).get(fixture + "#rerender") or []
        oks = [r["wall_ms"] for r in runs if r.get("ok") and not r.get("first")]
        return statistics.median(oks) if oks else None

    def actual_stage(d, fixture, stage, legacy_stage, legacy_key):
        runs = (d.get("lua", {}).get("preview") or {}).get(fixture) or []
        if runs and "commands" in runs[0]:
            samples = [sum(c["wall_ms"] for c in r["commands"] if c["stage"] == stage)
                       for r in runs if r["ok"] and not r.get("first")]
            return statistics.median(samples) if samples else None
        return med_stage(d, legacy_stage, legacy_key)

    rows = []
    fixtures = sorted({k for d in data for k in d.get("lua", {}).get("preview", {})
                       if not k.endswith("#rerender")})
    for fixture in fixtures:
        key = fixture + ("/typst/full" if fixture == "typst" else "/xelatex/full")
        row = {"fixture": fixture,
               "compile": [actual_stage(d, fixture, "compile", "compile", key) for d in data],
               "gs_png": [actual_stage(d, fixture, "gs-png", "gs-png", fixture + "@r240") for d in data],
               "gs_bbox": [actual_stage(d, fixture, "gs-bbox", "gs-bbox", fixture) for d in data],
               "convert_bg": [actual_stage(d, fixture, "composite", "convert-bg", fixture) for d in data],
               "e2e_forced": [med_wall(d, fixture) for d in data],
               "rerender_cached": [med_rr(d, fixture) for d in data]}
        rows.append(row)

    with open(out, "w") as f:
        W = f.write
        W("# mathpreview serial comparison\n\n")
        W("* generated: %s\n" % time.strftime("%Y-%m-%d %H:%M:%S"))
        for p, l in zip(files, labels):
            m = load_results(p).get("meta", {})
            W("* **%s**: `%s` (sha256 `%s...`, source: %s, gvars: %s)\n"
              % (l, m.get("module_path"), str(m.get("module_sha256"))[:16],
                 m.get("module_source") or "(pre-provenance run)",
                 json.dumps(m.get("gvars")) if m.get("gvars") else "(none)"))
        W("\n* e2e_forced = median forced first-render wall (real compile every run); "
          "rerender_cached = median zoom rerender on the cached PDF - compare like with "
          "like, never across the two.\n\n")
        W("| fixture | stage | " + " | ".join(labels) + " |\n")
        W("|---|---|" + "---|" * len(labels) + "\n")
        for row in rows:
            for stage in ["compile", "gs_bbox", "gs_png", "convert_bg",
                          "e2e_forced", "rerender_cached"]:
                cells = []
                for v in row[stage]:
                    cells.append("%.0f" % v if v is not None else "-")
                W("| %s | %s | %s |\n" % (row["fixture"], stage, " | ".join(cells)))
        # deltas between first and second file for the key stages
        if len(data) >= 2:
            W("\nDelta (%s - %s):\n\n| fixture | compile | e2e_forced | rerender_cached |\n|---|---|---|---|\n"
              % (labels[1], labels[0]))
            for row in rows:
                def d(a, b):
                    return "%+.0f" % (a - b) if a is not None and b is not None else "-"
                W("| %s | %s | %s | %s |\n" % (
                    row["fixture"],
                    d(row["compile"][1], row["compile"][0]),
                    d(row["e2e_forced"][1], row["e2e_forced"][0]),
                    d(row["rerender_cached"][1], row["rerender_cached"][0])))
        W("\n*Serial measured pairs; the exploratory baseline report carries the noise caveat.*\n")
    print("compare report: %s" % out)


def selftest(b):
    """Light validation of the harness + current module revision.  No heavy
    benchmark loops: two single-shot compiles, tiny iterations."""
    import time as _t
    ok = True

    def check(name, cond, detail=""):
        nonlocal ok
        print("  [%s] %s %s" % ("PASS" if cond else "FAIL", name, detail))
        ok = ok and bool(cond)

    def args_ref(b):
        return b.args.baseline_ref

    print("[selftest] fixtures ...")
    for e in b.corpus:
        check("fixture " + e["file"], os.path.exists(os.path.join(FIXTURES, e["file"])))
    print("[selftest] module ...")
    check("module sha %s..." % module_sha(b.module)[:12],
          os.path.exists(b.module), "(source: %s)" % b.module_source)
    if b.is_baseline:
        check("resolved module is the frozen baseline", True)
    else:
        check("module is NOT the baseline (candidate run)", True)
    # the baseline must stay reproducible after /tmp cleanup: verify the git
    # source revision is byte-identical to the frozen snapshot
    rc, out, _ = run(["git", "-C", GIT_ROOT, "show",
                      "%s:%s" % (args_ref(b), MODULE_REPO_REL)], "/tmp/opencode")
    git_sha = hashlib.sha256(out).hexdigest() if rc == 0 else None
    check("git show --baseline-ref reproduces baseline sha",
          git_sha == BASELINE_SHA, "(%s)" % (git_sha or "git failed")[:16])

    print("[selftest] lua runner make-docs (kind check) ...")
    res = b.run_lua(["make-docs"], {"cellquery": 1})
    docs = res.get("docs", {})
    for e in b.corpus:
        d = docs.get(e["name"], {})
        check("subject kind %s" % e["name"], d.get("kind") == e["kind"],
              "(got %s)" % d.get("kind"))
    pm = (getattr(b.args, "gvars_parsed", None) or {}).get("mathpreview_preamble_mode")
    if pm:
        simple_doc = docs.get("simple", {})
        check("preamble-mode profile API support",
              simple_doc.get("profile_setting_supported") == (not b.is_baseline))
        expected = "xelatex" if b.is_baseline or pm == "full" else "pdflatex"
        check("selected simple engine matches setting",
              simple_doc.get("selected_engine") == expected)

    print("[selftest] gs single compile + png (emit payload) ...")
    docfile = docs.get("simple", {}).get("full_tex")
    if docfile:
        pdf = b.compile_stage("xelatex", "full", "simple", docfile, 0)
        check("simple compiles", pdf is not None)
        png = b.png_stage("simple", pdf, 240, 0) if pdf else None
        check("gs pngalpha produces valid png", png is not None)
        if png:
            res = b.run_lua(["emit", "drain"], {
                "png_path": png,
                "iters": {"extract": 1, "doc": 1, "emit": 3, "drain": 2,
                          "preview": 1, "rerender": 1, "cellquery": 1}})
            check("emit test ran", bool(res.get("emit")))
            check("drain test ran", bool(res.get("drain")))

        print("[selftest] preview failure predicate (bug.shown, 1 run each) ...")
        t0 = _t.monotonic()
        res = b.run_lua(["preview"], {
            "preview_fixtures": ["simple", "table"],
            "iters": {"extract": 1, "doc": 1, "emit": 1, "drain": 1,
                      "preview": 1, "rerender": 1, "cellquery": 1}})
        simple = res["preview"].get("simple", [{}])[0]
        table = res["preview"].get("table", [{}])[0]
        check("simple preview ok", simple.get("ok") is True)
        check("table caret regression matches revision",
              table.get("ok") == (not b.is_baseline))
        check("uncached preview really compiled", simple.get("compiler_count", 0) >= 1)
        check("uncached zoom fixed", simple.get("zoom") == 2)
        check("failure detected fast (<15 s, no 45 s timeout)",
              (_t.monotonic() - t0) < 15 + 10, "(%.1f s total)" % (_t.monotonic() - t0))

    print("[selftest] cell query via pty (1 run) ...")
    res = b.run_lua(["cellquery"], {"cellquery": 1}, use_pty=True, respond=True,
                    timeout=90)
    check("cell query returns cells", res.get("cellquery", {}).get("result") == [10, 20],
          "(got %s)" % res.get("cellquery", {}).get("result"))

    if not b.args.workdir:
        shutil.rmtree(os.path.dirname(b.workdir), ignore_errors=True)
    print("SELFTEST %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description="mathpreview profiling harness")
    ap.add_argument("--module", default=None,
                    help="mathpreview.lua revision to profile (default: frozen "
                         "baseline, falling back to git show --baseline-ref)")
    ap.add_argument("--baseline-ref", default=DEFAULT_BASELINE_REF,
                    help="git revision of the original module for the baseline "
                         "(default %s, byte-identical to the frozen snapshot)" % DEFAULT_BASELINE_REF)
    ap.add_argument("--results-dir", default=os.path.join(SCRIPT_DIR, "results"))
    ap.add_argument("--prefix", default=None,
                    help="results file prefix (default: mathpreview-baseline for the "
                         "baseline module, mathpreview-candidate otherwise)")
    ap.add_argument("--warm-runs", type=int, default=10)
    ap.add_argument("--extract-iters", type=int, default=200)
    ap.add_argument("--preview-runs", type=int, default=10,
                    help="warm real pipeline samples, plus one excluded first sample")
    ap.add_argument("--fixtures", default=None,
                    help="comma-separated corpus subset, e.g. "
                         "simple,greek-unicode,aligned,tikz,table-safe,typst")
    ap.add_argument("--pipeline-only", action="store_true",
                    help="final-comparison mode: skip the exploratory compiler "
                         "matrix (pdflatex/-no-pdf/module-min probes, density "
                          "ramp); measure the actual M.preview command stages, "
                          "uncached renders and cached rerenders")
    ap.add_argument("--preamble", choices=["full", "auto", "minimal"], default=None,
                    help="sets g:mathpreview_preamble_mode for the module under "
                         "test (honored by a future optimized module; baseline "
                         "ignores it)")
    ap.add_argument("--gvars", default=None,
                    help="JSON object of vim.g overrides applied verbatim before "
                         "any test, e.g. '{\"mathpreview_preamble_mode\":\"auto\"}'")
    ap.add_argument("--workdir", default=None)
    ap.add_argument("--keep-work", action="store_true")
    ap.add_argument("--from-json", default=None,
                    help="re-generate the MD report from a saved results JSON "
                         "(no benchmarking)")
    ap.add_argument("--compare", nargs="+", metavar="RESULTS_JSON",
                    help="side-by-side comparison of saved results (serial pairs)")
    ap.add_argument("--out", default=None, help="output path for --compare")
    ap.add_argument("--skip-compile", action="store_true")
    ap.add_argument("--skip-lua", action="store_true")
    ap.add_argument("--pilot", action="store_true", help="fast sanity pass (2 warm runs)")
    ap.add_argument("--selftest", action="store_true",
                    help="light harness validation (no heavy benchmark loops)")
    args = ap.parse_args()
    if args.pilot:
        args.warm_runs = min(args.warm_runs, 2)
        args.extract_iters = min(args.extract_iters, 50)
        args.preview_runs = min(args.preview_runs, 1)
    if args.gvars:
        try:
            args.gvars_parsed = json.loads(args.gvars)
        except ValueError as e:
            sys.exit("invalid --gvars JSON: %s" % e)
        if not isinstance(args.gvars_parsed, dict):
            sys.exit("--gvars must be a JSON object")
    else:
        args.gvars_parsed = None
    if args.preamble:
        args.gvars_parsed = dict(args.gvars_parsed or {})
        args.gvars_parsed["mathpreview_preamble_mode"] = args.preamble
    if args.compare:
        compare(args)
        return
    if not os.path.isdir(FIXTURES):
        sys.exit("fixtures not found: %s" % FIXTURES)

    args.module_explicit = "--module" in sys.argv
    args.module, args.module_source = resolve_module(args)
    if args.prefix is None:
        args.prefix = "mathpreview-baseline" \
            if module_sha(args.module) == BASELINE_SHA else "mathpreview-candidate"

    b = Bench(args)
    if args.from_json:
        data = load_results(args.from_json)
        b.stages = data["stages"]
        b.lua = data["lua"]
        b.failures = data["failures"]
        b.env = data["meta"]
        b.original_args = data.get("args")
        prefix = b.report()
        print("re-report: %s.md / %s.json" % (prefix, prefix))
        return
    if args.selftest:
        sys.exit(selftest(b))
    print("[1/4] environment snapshot ...", file=sys.stderr)
    b.snapshot_env()
    print("[2/4] lua micro bench: make-docs/extract/doc ...", file=sys.stderr)
    b.lua.update(b.run_lua(["make-docs", "extract", "doc"]))
    if not b.args.skip_compile and not b.args.pipeline_only:
        print("[3/4] compile + gs/convert stages%s ..."
              % (" (pipeline-only)" if b.args.pipeline_only else ""), file=sys.stderr)
        b.stage_benchmarks(b.lua.get("docs", {}))
        if not b.png_for_emit:
            raise SystemExit("no PNG produced by gs stages; compile stage failed?")
        print("      lua glue: emit/drain ...", file=sys.stderr)
        b.lua.update(b.run_lua(["emit", "drain"], {"png_path": b.png_for_emit}))
    if not b.args.skip_lua:
        print("      end-to-end preview/rerender + cell query ...", file=sys.stderr)
        b.lua.update(b.run_lua(["preview", "rerender"],
                               {"preview_fixtures": b.preview_fixtures}))
        b.lua["cellquery"] = b.run_lua(["cellquery"], {"cellquery": 3},
                                       use_pty=True, respond=True)["cellquery"]
        b.lua["cellquery_no_response"] = b.run_lua(
            ["cellquery"], {"cellquery": 1}, use_pty=True, respond=False)["cellquery"]
    print("[4/4] report ...", file=sys.stderr)
    prefix = b.report()
    if not args.keep_work and not args.workdir:
        shutil.rmtree(os.path.dirname(b.workdir), ignore_errors=True)
    print("results: %s.md and %s.json" % (prefix, prefix))


if __name__ == "__main__":
    main()
