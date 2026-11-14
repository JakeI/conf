# Neovim regression tests

Run the persistent offline suites:

```sh
python3 /home/dm5635/conf/vim/tests/run.py
```

The Lua suites run with `-u NONE`, mock external tools where appropriate, and
never submit editor text to a model. `startup_config.py` additionally loads the
real configuration with Markdown, TeX and CSV fixtures. It disables automatic
previews and checks initialization errors and CSV ftplugin state.

Real compiler/terminal tests and performance benchmarks are separate, opt-in
commands. They use synthetic text and images in their own `/tmp/opencode`
directories. Do not run performance measurements concurrently with compilation
stress tests.

From `vim/`, terminal integration is run separately:

```sh
python3 tests/kitty_pty_scenarios.py --suite sim
python3 tests/kitty_pty_scenarios.py --suite real
python3 tests/kitty_pty_scenarios.py --suite real --zellij
nvim --headless -u NONE -i NONE -n -l tests/frame_pixels.lua
```

`mathpreview_speed.lua` covers preamble-mode selection (auto/full/minimal),
the pdflatex fast path, recoverable-failure fallback classification, the
fls-validated bounded compile cache and engine-identity memoization, the web
rendering path (`g:mathpreview_engine` switch, delimiter stripping, the
loud-failure tex fallback, cached-svg zoom rerenders) and the unconditional
forward CUP in `_place_seq`. The protocol and layout suites pin
`preamble_mode="full"` and `mathpreview_engine="tex"` — engine selection is
the speed suite's job. `web_smoke.lua` (part of `run.py`) renders through the
REAL node+MathJax+rsvg pipeline in headless nvim; it needs `web/node_modules`
(`cd web && npm install`) and adds ~2 s.

The `sim` suite still uses a real Neovim TUI and ImageMagick; it avoids TeX
compilation. The `real` suite requires the locally installed TeX/Ghostscript
toolchain and now includes a scenario driving the REAL web pipeline
(node+MathJax → svg → rsvg-convert, correct corner placement, zoom re-render
without node). Neither suite sends text to an AI provider.

Measured performance benchmarks (real compilers, serial only):

```sh
python3 tests/bench_mathpreview.py --pipeline-only \
    --fixtures simple,greek-unicode,aligned,tikz,table-safe,typst \
    --warm-runs 10 --preview-runs 10 --preamble auto
python3 tests/bench_mathpreview.py --compare tests/results/<a>.json \
    tests/results/<b>.json
```

Add `--gvars '{"mathpreview_engine":"web"}'` (or `"tex"` / `"auto"`) to pin a
renderer for a run; web runs assert ≥1 node invocation per uncached render
and zero node invocations per cached rerender (the svg is zoom-independent).

Every uncached sample asserts at least one real compiler invocation and zoom
2.0; every cached rerender asserts zero compilers and zoom 2.25; the first
sample is excluded from medians. Commands are captured by wrapping the real
`vim.system` — the report shows observed stages, never a reconstructed
xelatex-only pipeline. `--selftest` validates the harness cheaply. Results
land in `tests/results/` with a module SHA-256 so numbers stay attributable.

Advanced Paste's mocked tests are separate from a live model smoke test.
`fixtures/proofreading_cases.json` supplies synthetic examples for such an
evaluation; containing those cases does not prove a model handles them correctly.

An explicit live smoke test sends two synthetic English/German examples through
the real proofreading action and the unchanged default model:

```sh
AIPASTE_LIVE=1 nvim --headless -u NONE -i NONE -n -l tests/proofreading_live.lua
```

This command contacts the configured AI provider. It is **not** included in
`run.py`; passing two examples is not a guarantee of general linguistic quality.

Proofreading uses a genuine system persona in an isolated temporary agent.
OpenCode cannot safely apply that agent to a continued session; use
`:AIPasteSession off` for this action. In session mode it reports the limitation
without changing the buffer or the existing session.

## What counts as a passing image test

- Decode actual Kitty protocol actions and track image data and placements.
  Merely finding an escape sequence in output is insufficient.
- Assert that at most one preview-owned placement exists after every transition.
  Replacement, loading, idle, error, cycle and clear must all obey this.
- Validate transmitted PNG data, not just its signature or an `a=t` marker.
- Check fullscreen coordinates against the active window's **text viewport**,
  including split offsets, gutters, padding and external margins.
- Exercise stale asynchronous completions, clear during compilation, and queued
  output. A stale image must not reappear.
- A Zellij DCS session-metadata packet is not evidence that graphics passed
  through to the outer terminal.

Zellij 0.46 specifics the harness accounts for (all measured with pty
probes, never assumed):

- Zellij first probes the outer terminal with `_Ga=q` capability queries.
  A real kitty answers `OK` for a well-formed transmission even when the
  referenced image id does not exist; answering `ENOENT` (image-existence
  semantics) makes Zellij disable APC passthrough entirely.
- With support established, Zellij does **not** forward the application's
  `f=100` PNG verbatim: it re-emits the image as its own `f=32,o=z`
  zlib-compressed raw-pixel stream (`t=d`), renumbers image ids into its
  internal 2000000000 range, and translates subsequent deletes back to its
  own ids. The fake terminal decoder materialises such transmissions as an
  equivalent RGBA PNG.
- Zellij re-bases placements onto its own tracked pane cursor, which
  measured one cell off diagonally from the real terminal cursor. The plain
  real suite pins exact positions; the Zellij scenario requires delivery
  within one cell and prints the measured offset.
- Session cleanup removes only the uniquely named session the test created.

The tests must fail for the relevant broken behavior before its fix. Fix
incomplete terminal emulation rather than weakening a failing assertion.

## Final visual acceptance in Ghostty

Automation cannot certify aesthetics or actual screen paint. In Ghostty, both
directly and through Zellij:

1. Preview a formula: check padding, rounded border, translucent backdrop and
   upper-right external margin.
2. Move between equations and then outside them: only one of content, hourglass,
   error or idle Sigma should be visible; Sigma disappears after five seconds.
3. Cycle through all corners and return to the equation: no leftovers, and the
   chosen corner persists.
4. Use fullscreen in each side of an asymmetric split. Both a formula and a
   raster image should be centered in that split's text area.
5. Clear while a render is pending, and toggle automatic preview off: neither
   action may be undone by a late render.
6. Change zoom: placement still fits; cached formulas must not recompile.

Do not delete or manipulate the user's Zellij sessions. Terminal integration
tests may remove only the uniquely named session they created.
