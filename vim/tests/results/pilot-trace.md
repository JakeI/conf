# MathPreview: measured pipeline

- Module SHA-256: `784002743f090fbb752e1692ef337b27a18aa5193670e468e1dae18b0e51b975`
- Measured: 2026-11-14 01:27:53 CET
- Settings: `{"mathpreview_preamble_mode": "auto"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| simple | pdflatex | 1 | 2415.3 | 2415.3 | 2627.4 | 1098.1 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| simple | 1028.9 | 0.0 | 79.9 | 54.7 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 6.1 ms median; result `[10, 20]`.
- cellquery_no_response: 211.1 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix pilot-trace --fixtures simple --gvars '{"mathpreview_preamble_mode": "auto"}'
```
