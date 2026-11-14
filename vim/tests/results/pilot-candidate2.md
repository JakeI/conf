# MathPreview: measured pipeline

- Module SHA-256: `ba8d4c37119388660f1ef598b55f7b619a40546cd62d3bd13e5a8c076abfe6c4`
- Measured: 2026-11-14 01:32:28 CET
- Settings: `{"mathpreview_preamble_mode": "auto"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| table-safe | pdflatex | 1 | 1146.0 | 1146.0 | 1141.3 | 224.2 |
| typst | typst | 1 | 500.6 | 500.6 | 508.2 | 176.4 |
| simple | pdflatex | 1 | 1134.0 | 1134.0 | 1606.9 | 149.4 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| table-safe | 936.4 | 0.0 | 102.2 | 97.4 |
| typst | 342.2 | 0.0 | 90.4 | 63.1 |
| simple | 991.7 | 0.0 | 83.7 | 50.8 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 6.0 ms median; result `[10, 20]`.
- cellquery_no_response: 209.2 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix pilot-candidate2 --fixtures simple,table-safe,typst --gvars '{"mathpreview_preamble_mode": "auto"}'
```
