# MathPreview: measured pipeline

- Module SHA-256: `0d7a680f7db2de570bcd82e03d429e0ad5e63dbdb1b07e3c1fcc36214b0e1f6f`
- Measured: 2026-11-14 02:39:28 CET
- Settings: `{"mathpreview_engine": "tex"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| typst | typst | 1 | 495.5 | 495.5 | 716.1 | 249.4 |
| simple | pdflatex | 1 | 998.6 | 998.6 | 1499.5 | 149.5 |
| aligned | pdflatex | 1 | 1220.7 | 1220.7 | 1259.7 | 220.4 |
| greek-unicode | xelatex | 1 | 3019.5 | 3019.5 | 2756.8 | 173.2 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| typst | 315.3 | 0.0 | 103.9 | 70.7 |
| simple | 863.2 | 0.0 | 85.8 | 43.0 |
| aligned | 995.9 | 0.0 | 108.7 | 100.1 |
| greek-unicode | 2852.5 | 0.0 | 87.1 | 71.4 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 5.9 ms median; result `[10, 20]`.
- cellquery_no_response: 208.5 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix webpilot-tex --fixtures simple,greek-unicode,aligned,typst --gvars '{"mathpreview_engine": "tex"}'
```
