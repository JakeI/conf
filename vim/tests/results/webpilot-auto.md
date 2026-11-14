# MathPreview: measured pipeline

- Module SHA-256: `0d7a680f7db2de570bcd82e03d429e0ad5e63dbdb1b07e3c1fcc36214b0e1f6f`
- Measured: 2026-11-14 02:41:02 CET
- Settings: `{"mathpreview_engine": "auto"}`
- Fixed cells: 10×20 px; uncached zoom 2.0, rerender zoom 2.25.
- Compile cache cleared and disabled before **every** uncached render.
- Every uncached run asserted ≥1 compiler; every cached rerender asserted 0.
- First sample excluded from warm medians/p95. Serial commands, no test-suite concurrency.
- Headless callback/encoding time, **not** terminal paint latency; cell detection is excluded from these pipeline times.

| fixture | observed compiler | warm n | uncached median | p95 | first | cached rerender |
|---|---|---:|---:|---:|---:|---:|
| simple |  | 1 | 617.1 | 617.1 | 1171.1 | 95.5 |
| greek-unicode | xelatex | 1 | 4530.4 | 4530.4 | 3981.0 | 164.9 |

## Actual asynchronous command durations (warm medians, ms)

Commands are captured independently by wrapping the real `vim.system`; no reconstructed XeLaTeX-only pipeline is substituted for auto mode.

| fixture | compile | gs bbox | gs png | composite |
|---|---:|---:|---:|---:|
| simple | 0.0 | 0.0 | 0.0 | 108.1 |
| greek-unicode | 3886.0 | 0.0 | 87.1 | 68.0 |

Exact argv, exit codes, pixel sizes and individual samples are retained in the JSON.

## Cell-query diagnostic (not native TUI metadata)

- cellquery: 5.8 ms median; result `[10, 20]`.
- cellquery_no_response: 208.6 ms median; result `None`.

## Reproduce

```sh
cd /home/dm5635/conf/vim
python3 tests/bench_mathpreview.py --pipeline-only --module /home/dm5635/conf/vim/lua/mathpreview.lua --warm-runs 2 --preview-runs 1 --prefix webpilot-auto --fixtures simple,greek-unicode --gvars '{"mathpreview_engine": "auto"}'
```
