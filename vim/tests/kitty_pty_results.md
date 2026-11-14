# mathpreview pty integration harness — results (revision 2026-11-13, post-review)

Owner: pty-simulation subagent.  Files: `pty_mathpreview.py` (harness + worker),
`kitty_terminal.py` (independent semantic kitty decoder, spec-exact deletes +
full PNG/zlib validation), `kitty_parser_unit.py` (51 unit tests, all passing),
`kitty_pty_scenarios.py` (scenario suites).

## Harness architecture (verified end-to-end, post independent review)

- The user's nvim is a 0.12-dev AppImage that splits into a TUI process (holds
  the pty) plus a detached `--embed` core where ALL Lua runs.  The core has no
  controlling terminal (`io.open("/dev/tty")` fails; `uv.fs_open("/dev/tty")`
  → ENXIO).
- **Review fix applied: `subprocess.Popen(..., stderr=slave)`** (real
  terminals have stdout+stderr on the tty; no separate `nvim-stderr.log`).
  The FFI `adopt_tty`/dup2 production-IO mutation was REMOVED from the worker:
  the module now runs completely unmodified.  fd evidence recorded by the
  worker's `fd_diag()` (re-checkable with `ls -l /proc/<core-pid>/fd`):
  core fd 0 and fd 2 = `/dev/pts/N` (the pty), fd 1 = an nvim-internal pipe —
  yet every module frame reaches the fake terminal (module's `/dev/tty`→stdout
  fallback writes land on the pty via the inherited stdio fds).
- **Cell-query handshake (empirically settled):** with stderr on the pty the
  query child inherits fd 2 = the pty, so `printf "\033[16t" >&2` REALLY
  delivers the query (decoder counts `cell_queries == 2` incl. retry, and the
  fake terminal answers both).  The write path of the reviewer's model is
  confirmed.  The READ path cannot win: the response lands in the pty input
  queue where nvim's own TUI process (fd 0, epoll-armed since startup) races
  the query child's fresh `dd < $(tty)`; measured **0/5 wins** for the child
  (deterministic, matches the module's own documented race analysis).  The
  module therefore takes its documented 10x20 fallback under this nvim
  build — asserted with evidence in
  `test_cell_query_answered_but_response_races_away`, and the
  intentionally-withheld-answers variant in
  `test_cell_query_muted_falls_back` (new `answer_cell_query=False` /
  `mute_cell_query` harness flag).  NOT hardcoded as required behaviour: the
  deterministic sanctioned paths are `_cell_override` (now) and the upcoming
  public `g:mathpreview_cell` (test pending on the layout agent).
- `stop()` kills the whole descendant tree (AppImage core is in its own
  session, `killpg` can't reach it).  Verified: no orphan nvim processes and
  no leftover zellij sessions after runs.

## Simulator suite (`python3 tests/kitty_pty_scenarios.py --suite sim`)

**Current module: 9/9 PASS** (~17 s, no LaTeX; deterministic across repeat
runs).  `convert`-based raster paths run for real.  Scenario assertions are
layout-ABI-independent where possible (positions recomputed from the
decoder's transmitted dims, not the module's state bookkeeping) to stay
robust while the layout agent evolves the module.

| scenario | verifies |
|---|---|
| init geometry | 12x23 cells (override), win 140x38 → 1680x874 px, screenpos mapping, fd evidence (core fd0/fd2 = pty) |
| cell query (real path) | query reaches terminal (cell_queries ≥ 1), terminal answers, response races TUI reader → documented 10x20 fallback |
| cell query (muted) | terminal withholds answer by design → same documented fallback |
| emit lifecycle | transmit → place (240,115) → stable `p=1` replace → absent-`p=` creates additional placement → synthetic invalid `a=p,d=A` rejected with placements intact → `d=i` frees placements/keeps data → `d=I` frees data |
| per-id deletes | unrelated image survives; unknown-id delete is a silent no-op; delete-all clears |
| preview corner (30x30 png) | hourglass → content; decorated image placed pixel-sized (c/r None) at the UR corner per the independently recomputed `_corner_pos` on the actually-transmitted dims; max_visible == 1 (atomic transitions) |
| preview full (900x900 png) | convert downscale+frame; centered px == recomputed from transmitted dims; center within ±2 px of window center; fully inside window |
| failure path (corrupt sig) | pending drains, state nil, exactly one bug-icon placement at the UR corner, bug data cached as owned icon |
| clear while pending | superseded convert produced its workdir png (`r<seq>/*.png`), then: state nil, owned empty, 0 placements, 0 images — nothing resurrected |

## Unit suite (`python3 tests/kitty_parser_unit.py`) — 51/51 PASS

Spec-exact delete semantics (per
https://sw.kovidgoyal.net/kitty/graphics-protocol/#deleting-images):

- `a=d` WITHOUT `d` key is VALID: deletes all visible placements, data kept.
- `d=p/P` targets CELL `x=/y=` (NOT a placement id); full cell-span
  intersection (multi-cell placements hit by any covered cell).
- `d=i,i=ID,p=PID` deletes exactly one placement (the production form);
  `d=i/i` all placements of the image.  Lowercase keeps data, uppercase
  frees the named image's data even when it already had no placements.
- `d=c/q/x/y/z/r/n` implemented; `d=n/I` newest-by-number tracking;
  `d=f/F` (animation) = valid-but-not-emulated → recorded in `unsupported`,
  NEVER an error.  Unknown selectors still error.
- Any delete aborts an in-flight chunked upload (orphan tail chunk then
  errors, partial data never materialises).
- PNG validation now FULLY decompresses the IDAT zlib stream (deflate +
  Adler-32), not just chunk CRCs; `make_corrupt_png(kind="zlib")` corrupts
  the payload with CRC kept valid so only decompression can catch it.

## Baseline revision — semantic failure proof (decoder-verified)

`--baseline` (old revision in /tmp/opencode/nvim-revision-baseline): **3/9
pass, 6 fail**.  The failures are genuine baseline behaviour, not harness
artifacts:

1. **No stable replace** — `_place_seq` omits the explicit `p=` placement id,
   so every re-place creates an ADDITIONAL placement: the lifecycle test
   times out waiting for the move (placements accumulate).
2. **Invalid delete frames** — baseline emits `a=p,d=A` (a `d` selector on a
   placement request), which a spec-compliant terminal must reject; nothing
   was ever deleted.  (Docstrings claiming "the current module" emits this
   were updated: the current module's deletes are valid.)
3. **Fixed small image ids** (1, 2, …) — collision-prone against other
   terminal applications (current module seeds a session-unique random base).
4. **Failure path breakdown** — failure preview errors instead of showing
   exactly one bug icon.
5. **No full-mode centering** — full-mode preview never produces the centered
   state/placement the suite requires.
6. **No render-in-flight tracking** — baseline has no `M._pending`, so
   "clear while pending" cannot even arm (had_state=false documents the gap).

## Deferred (coordinator-gated)

- `--suite real`: 8 real xelatex/gs scenarios are implemented in
  `kitty_pty_scenarios.py` (corner success, invalid-LaTeX failure image, idle
  Σ via real keys + teardown, cached re-entry without retransmit, 4-corner
  cycle, full vector centered, tiny window, clear-while-compiling); workdir
  milestones made ABI-independent (`r<seq>/*.png`).  Incidental evidence they
  will run: a CursorHold auto-preview during an early debug run compiled
  `$ E = mc^2 $` end-to-end and placed the rendered PNG.
- `--zellij`: unique-session wrapper frame check implemented
  (`delete-session <own-name> --force` in `finally`); not yet exercised.
- `g:mathpreview_cell` override test: pending on the layout agent's public
  variable (hook point already documented in `SimHandshake`).
