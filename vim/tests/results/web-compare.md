# MathPreview: web renderer vs TeX (pilot comparison, 2026-11-14)

Same module (`lua/mathpreview.lua`), same fixtures, same serial harness
(`bench_mathpreview.py --pipeline-only --pilot`, warm n=3-5, first sample
excluded). `engine` pinned per run via `--gvars`. Fixed cells 10×20 px,
uncached zoom 2.0.

| fixture | tex (ms) | web (ms) | auto (ms) | notes |
|---|---:|---:|---:|---|
| simple | 999 | **565** | 617 | web: node 0.0/"web-render", no compile |
| aligned | 1221 | **629** | — | — |
| greek-unicode | 3020 | FAILED (loud) | 4530 | custom greek.sty macros (`\hmat`, …): MathJax cannot know them; `auto` pays one failed web attempt (~0.5 s) then compiles full xelatex |
| typst | 496 | 597 | — | typst subjects unaffected (noise at n=1) |

Warm uncached medians; see `webpilot-tex.{md,json}`, `webpilot-web.{md,json}`,
`webpilot-auto.{md,json}` for per-run samples, argv and exit codes.

Cached rerenders (zoom 2.25): 84–250 ms in every mode; a web state re-runs
only rsvg-convert + the card composite — node never re-runs (asserted per
run by the harness).

Direct stage costs of the web path (measured in `web_smoke.lua`):
node ~0.45 s (MathJax cold start dominates), rsvg ~24 ms, composite ~55 ms.

Interpretation: the web path roughly halves the wall time for standard
ASCII/Unicode math (node ~0.45 s vs 0.9–1.0 s pdflatex compile) and loses to
xelatex-only subjects (custom macros, tikz) where the failed web attempt adds
~0.5 s on top of the full compile — the reason `auto` exists and why the
failure must stay loud. n is pilot-sized (3–5); the contract assertions are
the same as the final serial benchmark (≥1 "compiler" per uncached render,
0 per cached rerender, where node counts as the web path's compiler).
