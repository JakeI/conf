# MathPreview: measured pipeline

- Module SHA-256: `0d7a680f7db2de570bcd82e03d429e0ad5e63dbdb1b07e3c1fcc36214b0e1f6f`
- Measured: 2026-11-14 02:40:41 CET
- Settings: `{"mathpreview_engine": "web"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| greek-unicode |  | 0 | FAILED | - | - | - |
| aligned |  | 1 | 629.4 | 629.4 | 547.3 | 128.0 |
| typst | typst | 1 | 597.1 | 597.1 | 599.4 | 183.0 |
| simple |  | 1 | 565.3 | 565.3 | 1201.3 | 84.1 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| greek-unicode | - | - | - | - |
| aligned | 0.0 | 0.0 | 0.0 | 153.2 |
| typst | 401.2 | 0.0 | 123.2 | 68.0 |
| simple | 0.0 | 0.0 | 0.0 | 98.6 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

**Failed** greek-unicode run 0: `no completed state`

**Failed** greek-unicode run 1: `no completed state`

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 5.9 ms median; result `[10, 20]`.
- cellquery_no_response: 210.2 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix webpilot-web --fixtures simple,greek-unicode,aligned,typst --gvars '{"mathpreview_engine": "web"}'
```
