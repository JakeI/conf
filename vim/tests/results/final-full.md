# MathPreview: measured pipeline

- Module SHA-256: `ba8d4c37119388660f1ef598b55f7b619a40546cd62d3bd13e5a8c076abfe6c4`
- Measured: 2026-11-14 01:37:13 CET
- Settings: `{"mathpreview_preamble_mode": "full"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| tikz | xelatex | 10 | 3096.0 | 3866.2 | 3331.1 | 155.7 |
| simple | xelatex | 10 | 2538.9 | 2784.3 | 3111.2 | 139.3 |
| greek-unicode | xelatex | 10 | 2517.5 | 2643.2 | 2626.4 | 160.4 |
| aligned | xelatex | 10 | 2534.9 | 2713.1 | 2634.0 | 202.7 |
| typst | typst | 10 | 394.9 | 687.6 | 372.2 | 166.7 |
| table-safe | xelatex | 10 | 1545.9 | 1738.0 | 1410.8 | 177.3 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| tikz | 2938.9 | 0.0 | 74.8 | 66.1 |
| simple | 2396.8 | 0.0 | 77.9 | 48.9 |
| greek-unicode | 2363.0 | 0.0 | 82.1 | 61.3 |
| aligned | 2346.7 | 0.0 | 94.6 | 85.4 |
| typst | 267.7 | 0.0 | 69.1 | 58.4 |
| table-safe | 1354.6 | 0.0 | 88.3 | 87.8 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 5.9 ms median; result `[10, 20]`.
- cellquery_no_response: 210.8 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 10 --preview-runs 10 --prefix final-full --fixtures simple,greek-unicode,aligned,tikz,table-safe,typst --gvars '{"mathpreview_preamble_mode": "full"}'
```
