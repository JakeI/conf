# MathPreview: measured pipeline

- Module SHA-256: `784002743f090fbb752e1692ef337b27a18aa5193670e468e1dae18b0e51b975`
- Measured: 2026-11-14 01:26:34 CET
- Settings: `{"mathpreview_preamble_mode": "auto"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| simple | pdflatex | 1 | 3843.4 | 3843.4 | 5182.9 | 1059.1 |
| table-safe | pdflatex | 1 | 2329.2 | 2329.2 | 2405.6 | 1144.2 |
| typst | typst | 1 | 468.4 | 468.4 | 1100.6 | 160.0 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| simple | 1420.5 | 0.0 | 122.4 | 82.6 |
| table-safe | 898.8 | 0.0 | 93.5 | 96.2 |
| typst | 308.6 | 0.0 | 86.9 | 68.4 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 7.1 ms median; result `[10, 20]`.
- cellquery_no_response: 211.0 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix pilot-candidate --fixtures simple,table-safe,typst --gvars '{"mathpreview_preamble_mode": "auto"}'
```
