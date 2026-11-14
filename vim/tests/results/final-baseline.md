# MathPreview: measured pipeline

- Module SHA-256: `15825df9010a37903aa0fcdc720b37c1eae4bd07318d94e87c0bfdc1f79a6107`
- Measured: 2026-11-14 01:34:15 CET
- Settings: `null`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| simple | xelatex | 10 | 2646.2 | 2865.5 | 3480.4 | 103.0 |
| typst | typst | 10 | 457.7 | 485.1 | 450.6 | 129.5 |
| greek-unicode | xelatex | 10 | 2674.7 | 2825.1 | 2486.1 | 111.0 |
| aligned | xelatex | 10 | 2931.0 | 3112.5 | 2488.2 | 171.6 |
| table-safe | xelatex | 10 | 1809.4 | 1859.1 | 1830.0 | 162.0 |
| tikz | xelatex | 10 | 3806.4 | 3996.5 | 3959.9 | 132.2 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| simple | 2535.3 | 0.0 | 86.2 | 22.1 |
| typst | 334.8 | 0.0 | 93.0 | 28.9 |
| greek-unicode | 2561.6 | 0.0 | 88.1 | 26.4 |
| aligned | 2764.7 | 0.0 | 106.4 | 56.7 |
| table-safe | 1654.2 | 0.0 | 102.2 | 46.0 |
| tikz | 3676.9 | 0.0 | 87.7 | 34.0 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 5.5 ms median; result `[10, 20]`.
- cellquery_no_response: 1212.1 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /tmp/opencode/nvim-revision-baseline/mathpreview.lua --warm-runs 10 --preview-runs 10 --prefix final-baseline --fixtures simple,greek-unicode,aligned,tikz,table-safe,typst
```
