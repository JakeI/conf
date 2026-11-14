# MathPreview: measured pipeline

- Module SHA-256: `ba8d4c37119388660f1ef598b55f7b619a40546cd62d3bd13e5a8c076abfe6c4`
- Measured: 2026-11-14 01:39:54 CET
- Settings: `{"mathpreview_preamble_mode": "auto"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| simple | pdflatex | 10 | 1097.4 | 1179.2 | 1511.0 | 145.5 |
| greek-unicode | xelatex | 10 | 2557.2 | 2997.0 | 2708.4 | 161.6 |
| tikz | xelatex | 10 | 3412.9 | 3633.5 | 3598.7 | 172.9 |
| typst | typst | 10 | 448.7 | 469.9 | 457.3 | 159.0 |
| table-safe | pdflatex | 10 | 1022.5 | 1152.0 | 1105.2 | 200.3 |
| aligned | pdflatex | 10 | 1080.6 | 1202.3 | 1212.2 | 200.1 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| simple | 954.9 | 0.0 | 88.5 | 52.3 |
| greek-unicode | 2409.1 | 0.0 | 81.6 | 58.5 |
| tikz | 3244.7 | 0.0 | 80.4 | 71.4 |
| typst | 292.7 | 0.0 | 85.0 | 63.8 |
| table-safe | 829.7 | 0.0 | 92.9 | 90.9 |
| aligned | 890.6 | 0.0 | 93.4 | 86.7 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 6.1 ms median; result `[10, 20]`.
- cellquery_no_response: 209.5 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 10 --preview-runs 10 --prefix final-auto --fixtures simple,greek-unicode,aligned,tikz,table-safe,typst --gvars '{"mathpreview_preamble_mode": "auto"}'
```
