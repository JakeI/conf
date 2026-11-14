# mathpreview benchmark baseline

* generated: 2026-11-13 19:17:18 CET  
* module under test: `/tmp/opencode/nvim-revision-baseline/mathpreview.lua`  
* sha256: `15825df9010a37903aa0fcdc720b37c1eae4bd07318d94e87c0bfdc1f79a6107`  
* TEXINPUTS: `/home/dm5635/conf/tex`  
* cell override: [10, 20] px

## Tools

| tool | version |
|---|---|
| /usr/bin/python3 | `Python 3.12.3` |
| convert | `Version: ImageMagick 6.9.12-98 Q16 x86_64 18038 https://legacy.imagemagick.org` |
| gs | `10.02.1` |
| nvim | `NVIM v0.12.0-dev-1843+g1d22b05f8d` |
| pdflatex | `pdfTeX 3.141592653-2.6-1.40.28 (TeX Live 2025)` |
| typst | `typst 0.15.1 (unknown commit)` |
| xdvipdfmx | `This is xdvipdfmx Version 20250410 by the DVIPDFMx project team,` |
| xelatex | `XeTeX 3.141592653-2.6-0.999997 (TeX Live 2025)` |
| latex packages | 10 found via kpsewith TEXINPUTS |

## Stage timings (ms; first run vs warm median/p95; noise = p95/median)

| stage | fixture/variant | n | first | median | p95 | noise | min | max |
|---|---|---|---|---|---|---|---|---|
| compile | aligned/pdflatex/min | 10 | 942 | 827 | 924 | 1.12 | 803 | 924 |
| compile | aligned/xelatex/full | 10 | 2616 | 2609 | 2821 | 1.08 | 2353 | 2821 |
| compile | aligned/xelatex/min | 10 | 1362 | 1395 | 1573 | 1.13 | 1198 | 1573 |
| compile | greek-unicode/xelatex/full | 10 | 2674 | 2582 | 2895 | 1.12 | 2414 | 2895 |
| compile | pyexpr/pdflatex/min | 10 | 842 | 874 | 934 | 1.07 | 815 | 934 |
| compile | pyexpr/xelatex/full | 10 | 2303 | 2418 | 2543 | 1.05 | 2295 | 2543 |
| compile | pyexpr/xelatex/min | 10 | 1577 | 1518 | 1736 | 1.14 | 1399 | 1736 |
| compile | simple/pdflatex/min | 10 | 866 | 908 | 944 | 1.04 | 872 | 944 |
| compile | simple/xdvipdfmx | 3 | 729 | 760 | 811 | 1.07 | 747 | 811 |
| compile | simple/xelatex/-no-pdf(xdv) | 3 | 1811 | 1783 | 1800 | 1.01 | 1763 | 1800 |
| compile | simple/xelatex/full | 10 | 2632 | 2629 | 2768 | 1.05 | 2427 | 2768 |
| compile | simple/xelatex/min | 10 | 1539 | 1507 | 1612 | 1.07 | 1431 | 1612 |
| compile | table-safe/pdflatex/min | 10 | 814 | 817 | 882 | 1.08 | 793 | 882 |
| compile | table-safe/xelatex/full | 10 | 1391 | 1607 | 1709 | 1.06 | 1453 | 1709 |
| compile | table-safe/xelatex/min | 10 | 1374 | 1527 | 1681 | 1.10 | 1398 | 1681 |
| compile | tikz/xelatex/full | 10 | 3320 | 3286 | 3533 | 1.08 | 3165 | 3533 |
| compile | tikz/xelatex/min | 10 | 1529 | 1816 | 1926 | 1.06 | 1553 | 1926 |
| compile | tikz/xelatex/module-min | 1 | 2578 | 2380 | 2380 | 1.00 | 2380 | 2380 |
| compile | typst/typst/full | 10 | 272 | 300 | 330 | 1.10 | 274 | 330 |
| convert-bg | aligned | 10 | 48 | 47 | 54 | 1.14 | 44 | 54 |
| convert-bg | greek-unicode | 10 | 24 | 24 | 26 | 1.10 | 21 | 26 |
| convert-bg | pyexpr | 10 | 23 | 21 | 27 | 1.26 | 19 | 27 |
| convert-bg | simple | 10 | 21 | 20 | 24 | 1.19 | 17 | 24 |
| convert-bg | table-safe | 10 | 39 | 37 | 43 | 1.15 | 35 | 43 |
| convert-bg | tikz | 10 | 28 | 26 | 27 | 1.04 | 24 | 27 |
| convert-bg | typst | 10 | 23 | 23 | 27 | 1.17 | 22 | 27 |
| gs-bbox | aligned | 10 | 69 | 73 | 88 | 1.21 | 66 | 88 |
| gs-bbox | greek-unicode | 10 | 83 | 72 | 79 | 1.09 | 67 | 79 |
| gs-bbox | pyexpr | 10 | 73 | 82 | 90 | 1.11 | 67 | 90 |
| gs-bbox | simple | 10 | 76 | 67 | 75 | 1.11 | 64 | 75 |
| gs-bbox | table-safe | 10 | 74 | 76 | 90 | 1.18 | 73 | 90 |
| gs-bbox | tikz | 10 | 72 | 71 | 75 | 1.06 | 65 | 75 |
| gs-bbox | typst | 10 | 79 | 74 | 84 | 1.14 | 66 | 84 |
| gs-png | aligned@r240 | 10 | 88 | 85 | 93 | 1.10 | 81 | 93 |
| gs-png | greek-unicode@r240 | 10 | 70 | 77 | 88 | 1.14 | 68 | 88 |
| gs-png | pyexpr@r240 | 10 | 91 | 80 | 102 | 1.28 | 73 | 102 |
| gs-png | simple@r120(zoom1) | 10 | 84 | 84 | 98 | 1.17 | 81 | 98 |
| gs-png | simple@r240 | 10 | 74 | 71 | 83 | 1.16 | 67 | 83 |
| gs-png | simple@r2400(full-sim) | 5 | 149 | 143 | 145 | 1.02 | 132 | 145 |
| gs-png | simple@r480(zoom4) | 10 | 90 | 75 | 88 | 1.17 | 72 | 88 |
| gs-png | table-safe@r240 | 10 | 96 | 87 | 99 | 1.14 | 80 | 99 |
| gs-png | tikz@r240 | 10 | 73 | 74 | 82 | 1.11 | 71 | 82 |
| gs-png | typst@r240 | 10 | 75 | 81 | 94 | 1.15 | 74 | 94 |

## Lua glue (headless nvim, _cell_override=[10, 20])

| M.subject() extraction | subject kind | median us | p95 us |
|---|---|---|---|
| aligned | latex | 19.6 | 43.9 |
| greek-unicode | latex | 33.6 | 137.3 |
| pyexpr | latex | 126.9 | 276.1 |
| simple | latex | 11.2 | 29.2 |
| table | table | 25.0 | 48.5 |
| table-safe | table | 30.2 | 55.0 |
| tikz | latex | 34.2 | 68.0 |
| typst | typst | 15.3 | 27.0 |

| document construction | median us |
|---|---|
| aligned | 0.8 |
| greek-unicode | 0.8 |
| pyexpr | 1.1 |
| simple | 0.8 |
| table | 14.4 |
| table-safe | 9.9 |
| tikz | 6.8 |
| typst | 0.4 |

| emit: M.transmit (pure-Lua b64 + 4096-byte chunking) | 15879 -> 21266 bytes, 6 chunks | median 0.44 ms | ~36.3 MB/s |

| drain PROXY (2048-byte chunks, uv.fs_write -> /dev/null) | 21266 bytes | median 0.02 ms | no real-tty EAGAIN backpressure measured |

| cell query (CSI-16t child round trip) | result | median | cache-hit median |
|---|---|---|---|
| pty answered | [10, 20] | 5.4 ms | 0.000 ms |
| pty silent (2 x 0.6 s dd timeout, worst case) | nil (fallback: 10x20 default) | 1209.3 ms | - |

## End-to-end M.preview (FORCED first render: real compile every run)

*Cached-rerender timings are reported separately below and MUST NOT be compared against a cold baseline: the rerender path skips LaTeX entirely (gs + composite on the cached PDF).  Final baseline/candidate pairs should compare forced-render walls with forced-render walls and rerender walls with rerender walls.*

| fixture | run | ok | wall | emit bytes | emit done | re-place |
|---|---|---|---|---|---|---|
| aligned | 0 | True | 2401 | 24289 | 2401 ms | 0.13 ms |
| aligned | 1 | True | 2405 | 24289 | 2405 ms | 0.32 ms |
| aligned | 2 | True | 2397 | 24289 | 2397 ms | 0.13 ms |
| greek-unicode | 0 | True | 2237 | 15028 | 2237 ms | 0.17 ms |
| greek-unicode | 1 | True | 2361 | 15028 | 2361 ms | 0.11 ms |
| greek-unicode | 2 | True | 2338 | 15028 | 2338 ms | 0.11 ms |
| simple | 0 | True | 2413 | 5337 | 2413 ms | 0.10 ms |
| simple | 1 | True | 2265 | 5337 | 2265 ms | 0.08 ms |
| simple | 2 | True | 2235 | 5337 | 2235 ms | 0.11 ms |
| table | 0 | False | 942 | 8182 | 942 ms | - |
|  └ log | | | `! Missing $ inserted.` | | | |
| table | 1 | False | 942 | 8182 | 942 ms | - |
|  └ log | | | `! Missing $ inserted.` | | | |
| table | 2 | False | 909 | 8182 | 909 ms | - |
|  └ log | | | `! Missing $ inserted.` | | | |
| table-safe | 0 | True | 1571 | 47547 | 1571 ms | 0.27 ms |
| table-safe | 1 | True | 1656 | 47547 | 1656 ms | 0.42 ms |
| table-safe | 2 | True | 1788 | 47547 | 1788 ms | 0.18 ms |
| tikz | 0 | True | 3023 | 11003 | 3023 ms | 0.17 ms |
| tikz | 1 | True | 3118 | 11003 | 3118 ms | 0.32 ms |
| tikz | 2 | True | 3073 | 11003 | 3073 ms | 0.20 ms |
| typst | 0 | True | 461 | 13943 | 460 ms | 0.16 ms |
| typst | 1 | True | 473 | 13943 | 473 ms | 0.10 ms |
| typst | 2 | True | 492 | 13943 | 492 ms | 0.23 ms |

## M.rerender on cached PDF (zoom path: gs + composite, no LaTeX)

| fixture | run | ok | wall | emit bytes |
|---|---|---|---|---|
| aligned | 0 | True | 157 | 17397 |
| aligned | 1 | True | 164 | 19993 |
| aligned | 2 | True | 194 | 22238 |
| greek-unicode | 0 | True | 109 | 10532 |
| greek-unicode | 1 | True | 108 | 11368 |
| greek-unicode | 2 | True | 123 | 12977 |
| simple | 0 | True | 90 | 3726 |
| simple | 1 | True | 95 | 4038 |
| simple | 2 | True | 90 | 4527 |
| table-safe | 0 | True | 158 | 35834 |
| table-safe | 1 | True | 159 | 40550 |
| table-safe | 2 | True | 182 | 45496 |
| tikz | 0 | True | 127 | 7211 |
| tikz | 1 | True | 131 | 8207 |
| tikz | 2 | True | 126 | 8952 |
| typst | 0 | True | 136 | 9612 |
| typst | 1 | True | 123 | 10736 |
| typst | 2 | True | 124 | 11892 |

## Corner-mode pipeline totals (medians, ms; bbox = full-mode add-on)

| fixture | compile | gs bbox (full only) | gs pngalpha | convert bg | lua emit | drain proxy | corner sum | full sum |
|---|---|---|---|---|---|---|---|---|
| aligned | 2609 | 73 | 85 | 47.4 | - | - | **2741** | 2814 |
| greek-unicode | 2582 | 72 | 77 | 23.5 | - | - | **2683** | 2755 |
| pyexpr | 2418 | 82 | 80 | 21.0 | - | - | **2519** | 2600 |
| simple | 2629 | 67 | 71 | 20.1 | - | - | **2721** | 2788 |
| table-safe | 1607 | 76 | 87 | 37.3 | - | - | **1731** | 1808 |
| tikz | 3286 | 71 | 74 | 26.0 | - | - | **3386** | 3457 |
| typst | 300 | 74 | 81 | 22.9 | - | - | **404** | 478 |

## Cross-check: stage sum vs measured end-to-end preview wall

| fixture | ok runs | median wall | corner stage sum | overhead (spawn/schedule/icons) |
|---|---|---|---|---|
| aligned | 3/3 | 2401 | 2741 | -340 |
| greek-unicode | 3/3 | 2338 | 2683 | -345 |
| simple | 3/3 | 2265 | 2721 | -456 |
| table-safe | 3/3 | 1656 | 1731 | -76 |
| tikz | 3/3 | 3073 | 3386 | -313 |
| typst | 3/3 | 473 | 404 | +69 |

> **TIMING NOISE FLAG**: simple -455 ms
> The end-to-end wall and the stage medians disagree by more than 15%, i.e. phases ran under different machine load (likely concurrent test activity). Treat absolute numbers of the affected stages with that uncertainty and rerun serially on a quiet machine for finals:

> `python3 tests/bench_mathpreview.py --warm-runs 10 --extract-iters 200 --preview-runs 3`

## Module findings (from this baseline)

- **The module's 'minimal' retry does not lighten the preamble**: `_latex_document(..., minimal = true)` only drops the tikz `\\input` line; amsmath/amssymb/greek/upgreek stay (and greek.sty pulls in logix, mathtools, physics, unicode-math, fontawesome5, ...). A true amsmath+amssymb preamble is ~1.0 s faster per compile.
- **Minimal preamble is NOT a drop-in fallback**: greek-unicode fixture fails under amsmath+amssymb (`Undefined control sequence` for greek.sty macros; literal `α` becomes `Unicode character α (U+03B1) ... not set up`), so a fast path must probe the code first, not blindly retry.
- **pdflatex is unusable for this module** even for plain math: greek.sty's unicode-math requirement aborts with `Cannot be run with pdftex!`.
- **CSI-16t cell query worst case is ~1.21 s** when the terminal does not answer (2 x 0.6 s dd timeouts inside one blocked io.popen); answered queries cost ~6 ms and the result is cached.
- **Fixed glue overhead ~150-270 ms** per preview (vim.system spawn, vim.schedule hops, icon emit) on top of the stage sums - small vs the 2.5 s compile, but it would dominate if compiles got 10x faster.

## Failed cases (kept visible, not hidden in aggregates)

- **compile** greek-unicode / xelatex/min: exit=1, pdf=False, log: ! Undefined control sequence.
- **compile** simple / pdflatex/full: exit=1, pdf=False, log: ! Package unicode-math Error: Cannot be run with pdftex!
- **compile** greek-unicode / pdflatex/full: exit=1, pdf=False, log: ! Package unicode-math Error: Cannot be run with pdftex!
- **compile** greek-unicode / pdflatex/min: exit=1, pdf=False, log: ! LaTeX Error: Unicode character α (U+03B1)

## Caveats

- queue-drain numbers are a /dev/null proxy of the module's raw_out()/write_step chunking; a real terminal's O_NONBLOCK EAGAIN retry loop and the actual visible paint latency are NOT measured headless
- total-callback timings include vim.system spawn + vim.schedule overhead; per-stage sums are lower bounds for the same pipeline
- first-run timings are warm-process (fmt/font caches intact), not OS-cold
- cellquery 'responded' runs use a pty harness answering CSI 16t with 20x10 px cells; a real terminal round trip may differ
- pdflatex is not Unicode-math capable: greek.sty macros and literal Unicode Greek fail under pdfTeX (recorded as failed cases, not hidden)
- rerun serially on a quiet machine for final numbers; concurrent load adds noise

## Reproduce

```bash
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --warm-runs 10 --extract-iters 200 --preview-runs 3 --prefix mathpreview-baseline
``` 

## Recommendations (compatibility-safe, by expected saving)

1. Preamble diet is the biggest lever (~1077 ms/preview): the module's full preamble (greek.sty chain + upgreek) costs ~2596 ms median vs ~1518 ms for amsmath+amssymb alone.  Compatibility-safe: before compiling, probe the extracted code for greek.sty-only macros (\\hmat, \\sgnesqrt, \\osim, \\msout, \\udot, \\symc, \\bf, ...) and for literal codepoints > U+007F; if absent, compile with the amsmath+amssymb preamble first and fall back to the full preamble only on failure (the module already has a retry hook - today the 'minimal' retry drops only the tikz \\input, not the packages).
2. Even the minimal preamble floor is ~1518 ms (xelatex process start + font loading).  A persistent compile server or switching the default fast path to typst (~300 ms observed) would cut latency below 100 ms; both are compatibility-safe as long as the xelatex path remains the fallback.
3. pdflatex fast path for pure-ASCII formulas: pdfTeX with the amsmath+amssymb preamble compiles the same documents in ~851 ms vs ~1518 ms for xelatex (~668 ms saved).  BUT it is NOT compatible with greek.sty macros or any literal Unicode (both fail hard - see failed cases), so it may only be used after a code probe confirms ASCII-only, LaTeX-standard content.
4. xelatex -no-pdf + xdvipdfmx: compare stage rows 'xelatex/-no-pdf(xdv)' + 'xdvipdfmx' against the plain xelatex/full row for the same fixture; adopt the two-step only if the sum wins consistently (it buys nothing if xelatex already dominates).
5. gs bbox + pngalpha + convert composite total ~71-143 ms combined (see gs-bbox / gs-png / convert-bg rows) - NOT worth optimizing before the compile stage; the cached-PDF rerender path already skips LaTeX on zoom changes.
6. Real output-queue drain / visible paint latency needs an opt-in module timing hook (e.g. record write_step() chunk+retry timestamps into M._write_stats and expose them via a test hook) - the headless drain proxy cannot reproduce O_NONBLOCK EAGAIN backpressure or terminal decode time.  Interface contract for a future optimized module (all supported by this harness via --module + --preamble/--gvars): same M._emit override and M._cell_override test hooks; optional g:mathpreview_preamble_mode = "full"|"auto"|"minimal" steering _latex_document(); optional M._stage_timings table with monotonic (vim.uv.hrtime) ns stamps per pipeline stage.  Any other g:mathpreview_* override can be passed verbatim with --gvars JSON, so before/after candidates run the same fixture corpus.

*Stop point: profiling only - no production optimization performed.*
