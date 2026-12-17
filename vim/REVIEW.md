# Neovim Config Rewrite — Review Notes (2026-11-02)

The old 2,678-line `vimrc` (Vim/Neovim dual config, vimscript, vim-plug) was replaced by a
minimal, lazy-loading, Neovim-only Lua config.

**Backup:** full copy at `~/conf/vim.backup-2026-11-02/` and git commit `488c1fc`
("backup: old vim config before neovim rewrite (2026-11-02)") in the `~/conf` repo.
The old files (`vim/vimrc`, `vim/init.vim`, `vim/simple_vimrc`, …) were not modified.

## New layout

| File | Purpose |
|---|---|
| `vim/init.lua` | Entry point: options, global keymaps, autocmds, lazy.nvim setup |
| `vim/lua/plugins.lua` | All plugin specs (38 plugins) + plugin keymaps |
| `vim/lua/lsp.lua` | Manual LSP: `:LspStart` / `:LspStop`, mason, on-attach maps |
| `vim/lua/statusline.lua` | Built-in statusline + tabline (no plugin) |
| `vim/lua/extras.lua` | Resize mode, digraph helpers, ExecuteInShell, matlab_run, move_char |
| `vim/lazy-lock.json` | Snapshot of existing plugin revisions; no upgrades made during review |
| `vim/tests/check.lua` | Regression checks using the real config and installed plugins |

Entry: `~/.config/nvim/init.lua` is a symlink to `~/conf/vim/init.lua`. The old
`~/.config/nvim/init.vim` symlink was **removed** (Neovim aborts with "E5422: Conflicting
configs" when both `init.lua` and `init.vim` exist). The runtime path prepend of `~/conf/vim`
keeps the existing `UltiSnips/`, `colors/atom.vim`, `syntax/`, `ftdetect/` assets working.

## Startup performance (measured 2026-11-02, headless, same session)

| Config | Empty file | Single markdown file |
|---|---|---|
| Old `vimrc` | ~600 ms | ~730–800 ms |
| New config | **127–157 ms** | **213–353 ms** |

Roughly 4–5× faster. Lazy loading: Telescope/GitSigns/etc. load on first use or on `VeryLazy`;
filetype plugins (vimtex, matlab, csv, APL, BQN, just) load only for those buffers.
Julia currently loads on `VeryLazy` because of its global Unicode-completion hooks.

## LSP: manual only

LSP never starts automatically. Per file type, `:LspStart` (no argument) starts the
configured server, or `:LspStart clangd` names one:

| File type | Server (via mason) |
|---|---|
| c / cpp | clangd (+ clangd_extensions) |
| julia | julials |
| python | pyright |
| tex / markdown / text | ltex |

`gd` and other LSP navigation maps are installed on attachment (they currently remain in
that buffer after stopping the server). Mason binaries live in
`~/.local/share/nvim/mason/bin`; Mason adds this to `PATH` at `:LspStart` time.
Starting a server enables it for matching buffers until `:LspStop`; it is not per-buffer.

## OpenCode integration (opencode v2.2.1)

Via `nickjvandyke/opencode.nvim` (`~/.opencode/bin/opencode` on `PATH`), fitting the existing
leader scheme:

| Key | Action |
|---|---|
| `<leader>aa` | toggle OpenCode TUI (vertical split terminal) |
| `<leader>ai` | ask about cursor position (`@this:`) |
| `<leader>ab` | ask about buffer (`@buffer:`) |
| `<leader>ad` | ask about diagnostics (`@diagnostics:`) |
| `<leader>as` | pick OpenCode action (prompts + commands) |
| `<leader>ac` | pick OpenCode command |
| `<leader>ap` (visual) | send selection as prompt (`@this`) |
| `<leader>ao` | operator: apply prompt over motion / `.`-repeatable |

---

# Removed (candidates you may want to skim)

## Removed in second pass (2026-11-02, after your review)
- **Floating terminals (F8/F9/F10/F12)** — the floaterm replacement was removed entirely;
  you no longer use float terms. Split terminals remain: `<leader>bt` / `<leader>bT`.

## Dead weight / was already commented out
- **coc.nvim**, **coq_nvim** (+ coq.artifacts, coq.thirdparty) — completion/LSP blocks were
  commented out. LSP is now manual (`:LspStart`), no completion engine installed.
- **AutomaticLaTexPlugin** — obsolete with vimtex.
- Netrw junk comment blocks and the `t_UT`/`t_SI` terminal escape hacks — obsolete on modern
  Neovim.
- Host-name gating (`IRS-Illerhaus` `fullconfigs` checks) — config now host-independent.

## Replaced by built-in Neovim features
- **vim-airline** (+ themes, airline-tablemode) → built-in `statusline`/`tabline`
  (`lua/statusline.lua`). No plugin at all.
- **vim-floaterm** (+ fzf-floaterm) → built-in floating terminals (`lua/extras.lua`,
  F8/F9/F10/F12) — **removed again in second pass** (unused).
- **vim-which-key / WhichKey** → `folke/which-key.nvim` (already maintained for Neovim,
  loaded lazy; `<leader>sh` opens the hint popup).
- **vim-sensible**, **vim-vinegar** — sensible defaults are in `init.lua`; vinegar folded
  into kept netrw.
- **vim-expand-region** → removed; no replacement incremental-selection mapping is
  currently configured (`gnn` was incorrectly listed here previously).
- **vim-json**, **haskell-vim**, **vim-glsl**, **julia-syntax.vim**, **vim-pandoc(-syntax)** →
  Treesitter parsers / existing ftplugins cover highlighting.
- **suda.vim** → built-in `<leader>bw` (`:w !sudo tee`) kept from old config.

## Replaced by a better/maintained plugin
- **fzf + fzf.vim + coc-fzf** → **telescope.nvim** (+ plenary). Same leader groups; see
  changed keys below.
- **vim-gitgutter / git-blame.nvim / nerdtree-git-plugin** → **gitsigns.nvim** (lazy, on
  git buffer).
- **vim-matchit** → **vim-matchup** (already kept).
- **tcomment_vim** → **tpope/vim-commentary** (kept).
- **bqf** (quickfix preview) → removed; `[q`/`]q` and quickfix kept, preview dropped.
- **vim-nerdtree-syntax-highlight / fern-renderer-nerdfont / fern-renderer-devicons** →
  dropped with their file managers.

## File managers consolidated to netrw
- **nerdtree**, **fern** (+ fern-mapping-fzf, fern-hijack, fern-preview), **nvim-tree**,
  **chadtree**, **broot.nvim**, **vifm.vim**, **vim-vinegar** — all removed. Netrw is kept:
  `<leader>nn` = `:Lexplore 30` sidebar toggle. Icons/dirs plugins (vim-devicons, nvim-web-devicons) dropped
  with them.

## UI chrome / appearance
- **minimap.vim**, **indentLine**, **vim-cursorword**, **vimade**, **SimpleSmoothScroll**,
  **folddigest.vim**, **tagbar**, **calendar.vim** (both itchyny & mattn), **catppuccin**,
  **space-vim-theme** — removed; `colors/atom.vim` stays as colorscheme.
  (tagbar: `<leader>nB`/`<leader>nb` were unbound until 2026-11-18, when
  **aerial.nvim** took over the symbol outline on the same keys — see below.)

## Other removed integrations
- **firenvim** — browser/editor bridge, no longer part of this setup.
- **YouCompleteMe** — compilation and a local ycmd server no longer needed.
- **vimspeak**, **klog**, **kmonad-vim** — omitted niche integrations.

These removals are not evidence that those plugins contain telemetry. Background update
checks are disabled; explicit installs/updates, language-server installation and OpenCode
can use the network. This configuration review is not a full security audit of dependencies.

## Misc
- **vim-move** → custom `<A-J/K/H/L>` move maps kept in `init.lua` (same keys).
- **hologram.nvim** (markdown image preview) → removed; `<leader>ep` img-paste kept.
- **mdnav** → removed (vim-markdown follows links with `Enter` reasonably).
- **unicode.vim / vim-isotope** → removed; custom digraph helpers kept in `init.lua`.
- **vim-renumber, vis, vim-addon-qf-layout, vim-pursuit, vim-boxdraw/boxdraw** → removed;
  the `ascii2box.pl` map `<leader>db` is preserved.
- **honza/vim-snippets** → removed; your own `vim/UltiSnips/` snippets remain via UltiSnips.
- **ltex_extra.nvim** → removed (commented out before; ltex-ls works without it).
- Updated org name: **williamboman/mason** → **mason-org/mason** (GitHub org moved).

---

# Changed shortcuts (everything else kept identical)

Kept exactly as before: `<space>` leader groups `f`/`s`/`g`/`n`/`c`/`b`/`e`/`r`/`w`/`d`/`t`/
`x`/`l`/`q`/`v`/`F`/`S` (minus items below), `ü`=z=, `s`=update, `<A-h/j/k/l>` window
navigation, `<A-n/p>`/`<A-N/P>` tabs & buffers, `<A-J/K/H/L>` line/char move, resize mode
`<C-w>. , > <`, `gs`, `go`=xdg-open, `gA`, `gm`, `gZ`, `gz` (tags picker), quickfix/location
`[q ]q [l ]l` groups, `K` matlab help, UltiSnips keybinds, vimtex `<leader>x*` family
(extended), markdown `!`=medieval, `ga`=EasyAlign, comment/surround keys.

| Key | Old | New |
|---|---|---|
| `<leader>fl` | fzf `:Lines` (open buffers) | Telescope live_grep (project-wide) |
| `<leader>fL` | — | lines in current buffer (new) |
| `<leader>nB` | `:TagbarToggle` | aerial symbol outline toggle (cursor stays) |
| `<leader>nb` | `:TagbarOpen j` | aerial symbol outline open + jump |
| `<leader>nj` | echo b:terminal_job_id | unbound (floaterm gone) |
| `<leader>fx` | vimtex fzf `ctli` picker | unbound (vimtex has richer `<leader>x*` maps) |
| `<leader>gF` | `:GitGutterFold` | unbound (gitgutter removed) |
| `<leader>gG` | `:GitGutterToggle` | gitsigns `toggle_signs` (same semantics) |
| `<leader>nn` | fern | netrw **sidebar** (`:Lex 30`, 30-col left panel, toggle) |
| `<leader>sh` | WhichKey popup | which-key.nvim hint loop (same purpose) |
| `<F8>` | floaterm new/cycle (`:Floaterms`) | **removed** (unused) |
| `<F9>` / `<F10>` | floaterm prev / next | **removed** (unused) |
| `<F12>` | floaterm toggle | **removed** (unused) |
| `Plug*` commands | `:PlugInstall` etc. | `:Lazy` (`:Lazy install`, `:Lazy update`, `:Lazy sync`) |
| (new) | — | `<leader>aa/ai/ab/ad/as/ac/ap/ao` OpenCode |
| (new) | — | `<leader>bf`, `<leader>gs` aliases for buffer/git pickers |

## Color schemes

The old `:Colors` command came from a removed picker plugin. Options now:

- `:colorscheme atom` — set a scheme at runtime (replace `atom` with any installed scheme;
  your `colors/atom.vim` still loads). Same interactive picker still exists as
  `<leader>fS` (Telescope colorscheme), though you don't need it.
- To change the default permanently, edit `init.lua` line ~114:
  `pcall(vim.cmd.colorscheme, "atom")` — built-in fallbacks like `habamax`, `vim`, `quiet`
  also work.

## Second-pass fixes (2026-11-02, after your review)

- **gitsigns attach error fixed** (`rhs: expected string|function, got nil` on open/save):
  `<leader>gG` now maps `gitsigns.toggle_signs` (the function `toggle_current_line_highlights`
  does not exist in gitsigns).
- **OpenCode TUI crash fixed** (`Unknown option 'nonumber'`): the `TermOpen` autocmd used
  `vim.opt_local.nonumber = true` — the `no`-prefixed names aren't valid option keys in Lua;
  it now sets `number = false` etc. `<leader>aa` works.
- **Statusline spell indicator compacted**: ` SPELL:en_us,de_de` → emoji flags with no
  punctuation, e.g. ` 🇬🇧🇩🇪` (`en→🇬🇧, de→🇩🇪, fr→🇫🇷 …`; unknown langs fall back to the
  plain code). Still on the left, right after the mode.
- **Tabline adaptive**: with one tab open it lists buffers (as before); as soon as more
  than one tab exists it shows tabs only (name of first non-netrw buffer per tab).
- **which-key modernized**: `preset = "helix"` — compact bottom panel like Helix editor /
  LunarVim instead of the floating classic popup. (No plugin switch needed; alternatives
  like mini.clue or hydra.nvim were considered but which-key's helix preset is exactly
  that look.)
- **which-key spec curated**: groups plus a meaningful set of leaf mappings added for
  Telescope find keys, OpenCode, gitsigns, buffer/window/config/edit/misc groups —
  deliberately not exhaustive.
- **`<leader>nn` opens a netrw sidebar** (`:Lex 30`, left, 30 columns, toggles) instead of
  replacing the whole window.
- **Floating terminals removed** (F8/F9/F10/F12 + `lua/extras.lua` implementation).

# Known limitations

- **LaTeX treesitter parser skipped**: the `latex` parser build fails against the system
  tree-sitter CLI (ABI mismatch on this 0.12.0-dev build). vimtex's own syntax highlighting
  covers tex files; revisit after the next nvim stable update.
- **vimtex version gate**: the installed VimTeX requires nvim ≥ 0.12.4 (or Vim 9.2).
  This 0.12.0-dev build is **below** that minimum. `g:vimtex_version_check = 0` bypasses
  the check, but doesn't guarantee compatibility. Upgrade Neovim, or pin a supported
  VimTeX release; no dependency upgrades/downgrades were made during this review.
- **vimtex inverse search**: upstream advises against filetype-only lazy loading because
  the global inverse-search command may be needed before a TeX buffer is open. This
  loading policy is unchanged; revisit if you use PDF-to-editor inverse search.
- **julia-vim** loads on `VeryLazy` rather than on `ft=julia` because its ftdetect registers
  global `BufEnter *` autocmds that error when the plugin is ft-gated.
- Old `~/.local/share/nvim` still contains leftover `tree-sitter-*` plugin dirs from the old
  setup — safe to delete manually.
- The first `:LspStart` explicitly loads/configures the LSP stack; later calls reuse it.
- `<leader>cl` reapplies main options/mappings/autocommands. Plugin configuration/module
  changes still require a fresh Neovim instance; it is not a full plugin hot-reloader.

## Performance / code-quality review (2026-11-04)

The current architecture is worth keeping. There is no justification for replacing the
plugin stack or changing shortcuts just to chase startup milliseconds. The useful gains
were in frequently executed rendering code and fixing lazy-loading/reload correctness.

### Applied

- **Word-count cache:** `wordcount()` scans the entire buffer on every invocation. Cache
  the total by buffer + changedtick, invalidate after edits, and release on buffer wipe.
  In a 50,000-line / 500,000-word stress test, unchanged redraws went from about **12.3 ms
  to 0.07 ms**. The first count after an edit still scans the buffer.
- **Cheaper tabline:** avoid `getbufinfo()`/`gettabinfo()` copying all buffer/tab variables
  on every redraw. Use focused APIs, keep the existing 15-buffer display limit, and count
  listed buffers in one pass. Stress test with 202 buffers (200 with 10 KB metadata): about
  **3.13 ms → 0.65 ms** per render; two buffers: **0.034 ms → 0.010 ms**.
- **Correct rendering:** diagnostic counts use numeric severity keys, inactive windows
  show their own metadata, literal `%` in names/branches is escaped, tab labels have
  proper click targets, and TABLE reflects the displayed buffer's actual table mode.
- **Filetype mappings:** Markdown/table/image/medieval/VimTeX shortcuts now apply to every
  matching buffer, not just whichever buffer triggered the plugin's one-time `config()`.
- **Safe reload:** named autocommand groups avoid accumulating duplicate callbacks;
  don't rerun `lazy.setup()` after initial setup. Removed unused helpers.
- **Mapping maintenance:** which-key reads actual mapping descriptions and lazy key
  stubs rather than a second, easily-stale copy. Telescope keys/descriptions live together;
  plugin functionality is still lazy. Existing snippet-list keys now call UltiSnips's
  actual list function instead of the removed fzf `:Snippets` command.
- **Manual LSP:** explicitly load the stack, preserve our commands after lspconfig loads,
  surface setup failures, avoid deprecated `require('lspconfig')`, and avoid replaying
  unrelated FileType hooks on every start. Start/stop and repeated start tested with clangd.
- **Other small fixes:** preserve OpenCode's terminal job across toggles; register visual
  lazy triggers; pass the visual range when resetting Git hunks; fix the Shell output
  buffer's invalid `noswapfile` Lua option, refresh/reuse it correctly, and parse UTF-8
  digraph characters correctly. Quote/pass filenames literally in chmod/open/sudo-write
  helpers (sudo itself was not invoked during testing).
- **Reproducibility:** `lazy-lock.json` is now beside the config. It is an exact copy of
  the previous lockfile; plugin revisions were not changed. Keep it in version control
  and use `:Lazy restore` if needed, rather than blindly updating dependencies.

### Startup measurements

Five same-machine headless samples per case; median through `NVIM STARTED`:

| Case | Before review | After review |
|---|---:|---:|
| Empty | 135 ms | 131 ms |
| `REVIEW.md` | 220 ms | 237 ms |

Treat startup as essentially unchanged, not a claimed speedup; the samples vary. These
headless timings exclude deferred UI work. An attached-UI smoke test separately checked
Telescope, the Helix-style which-key panel, Git attachment, initial Treesitter highlighting
and OpenCode terminal reuse. OpenCode used a local fake executable for that test, so no
model request was sent.

### Deliberately left alone

- Keep the existing shortcuts, theme, sidebar, tab/buffer policy, spell flags and manual LSP.
- Leave spelling/syntax/highlighting enabled as requested. Disabling them, or loading fewer
  Markdown helpers, could save more time but would be a feature/behaviour tradeoff.
- `:Shell`/Matlab helpers still run synchronously. Making them asynchronous is worthwhile
  only if you use slow commands there; it needs cancellation/lifecycle handling, not just
  a mechanical substitution.
- Avoid broad caching and extra abstraction elsewhere: most remaining setup code runs
  once, not per redraw. No additional plugins or background workers were introduced.

### Repeatable checks

From `~/conf/vim`, with plugins/parsers already installed:

```sh
nvim --headless -n "+lua dofile('tests/check.lua')"
# Also exercise installed clangd (starts a real local language server):
NVIM_TEST_LSP=1 nvim --headless -n "+lua dofile('tests/check.lua')"
```

The extended run passes 16 checks, including multi-buffer mappings, cache invalidation,
inactive-window metadata, tabline escaping/targets, real Git attachment, sidebar/terminals,
literal shell filenames, repeat reloads, snippet precedence and manual LSP. No plugin update
or model completion is part of these checks.

### TeX snippet-priority fix

The `bar`/`hat` overrides left `priority 100` active for later TeX snippets. This let the
derivative regex `([^dn])d` beat the global `fold` snippet (priority 10), producing
`fol{𝒹÷𝒹}`. Reset priority after the math overrides, keeping the fold definition unchanged.
Actual insert-mode tests checked `fold`, indented `fold`, `foldo`, `foldc` and the existing
` d`/`dd`/`nd` derivative expansions with Ctrl-J, including first-use lazy loading.

# Rollback

```sh
# restore the old config
rm ~/.config/nvim/init.lua
ln -s ~/conf/vim.backup-2026-11-02/init.vim ~/.config/nvim/init.vim
# plugins were never touched; vim-plug setup inside old init.vim will handle itself
```

(The backup dir is a full copy of `vim/` from 2026-11-02, including `vimrc`, `init.vim`,
`UltiSnips/`, `colors/`, `syntax/`, `ftdetect/`.)

## Table viewers (2026-11-12)

`vim-scimark` was replaced by `lua/tableview.lua`. The table-like structure under the cursor
is detected (LaTeX `tabular`/`longtable`, Typst `#table(...)`/`#grid(...)`, Markdown pipe
tables, wide-space separated columns), exported as TSV, and opened in a terminal viewer.

- `<leader>te` — open in the session's default viewer (`vim.g.table_viewer`, default sc-im).
  If the viewer binary is missing, an error is shown and nothing happens.
- `<leader>tE` — Telescope-select the viewer (sc-im / VisiData) and remember it for the
  session. `:TableView [name]` and `:TableViewer` are the underlying commands.
- When the viewer exits, the TSV is read back and the table is regenerated in the original
  syntax (cell contents update; Markdown/Typst/whitespace tables re-render fully, LaTeX keeps
  row rules and only updates cell contents positionally).
- Tests: `nvim --headless -n "+lua dofile('/tmp/opencode/tableview-test.lua')"` (round trips,
  error paths, fake-viewer edit loop) plus a real sc-im open/save/read-back check.

## Mouse click clamping (2026-11-12)

With `virtualedit=all`, clicking past end-of-line placed the cursor in virtual
space and typing there padded the line with spaces. Left clicks and drags are
now clamped to the last character (`init.lua`, `mouse_clamp`):

- `<LeftMouse>`/`<LeftDrag>` are `n`/`x` map-expr mappings calling
  `v:lua.MouseClampPress/Drag`. Past-EOL events are replayed as a `<Cmd>` call
  that emulates the default gesture at the clamped position (a click moves the
  cursor, a drag starts/extends visual selection, a click in visual mode leaves
  it — nvim 0.12 defaults). Presses clamp to the last character's byte column so
  no coladd virtual space lingers.
- In-line clicks/drags are emulated with the identical code path (drags cannot
  be replayed: a replayed drag event is coalesced away when the next real mouse
  event follows immediately, which broke the drag anchor at real drag speed).
- Multi-clicks are kept: double-click selects the word, triple-click the line
  (Lua-side tracking of same-cell presses within 500 ms).
- Clicks on the fold/sign/number columns, statusline/tabline and in terminal
  buffers replay the original key (default handling: fold toggling, window
  clicks, forwarding to the terminal app; terminal buffers additionally get
  buffer-local identity mappings via `TermOpen`).
- Tested with real SGR mouse input through a pty (`/tmp/opencode/mouse-final.py`,
  `mouse-fullcfg.py`): 16 checks + 5 full-config checks — clamping, no padding,
  in-line default, visual press/drag semantics, fast press→drag anchoring,
  double/triple click, cross-window clamping, statusline/tabline safety.

## Markdown: Obsidian-parity helpers (2026-11-12)

The three vault templater-js templates are ported to `lua/markdown.lua`, plus
heading level shifting. All mappings are buffer-local for markdown files
(`filetype_maps` now accepts an optional 4th element with the modes).

Clipboard path templates (`<leader>np` / `<leader>nP`, normal + visual):

- `<leader>np` — paste the clipboard as `<path>`: surrounding quotes stripped,
  backslashes normalized to `/`, wrapped in `<...>` with a `file://` scheme
  unless the path already carries one (`https://`, `mailto:`, `obsidian://`, …).
- `<leader>nP` — same path wrapped as `[text](<path>)`; the link text is the
  active selection, or the path's basename in normal mode.
- Template quirks kept: a multiline clipboard or a multiline selection is
  pasted raw without transformation. Clipboard is read from the `+` register
  (xclip fallback); a trailing newline (xclip) is trimmed.

Heading keys (insert mode; also on selections in visual mode):

- `<S-Down>` — insert a heading of the same level as the nearest heading at or
  above the cursor (h1 if none), below the cursor line; typing continues
  right after the `### ` prefix (port of
  `templater_insert_heading_of_same_level_as_above.md`).
- `<S-Left>` — promote: one `#` fewer on the nearest heading at or above the
  cursor (body text is fine; the heading itself moves).
- `<S-Right>` — demote: one `#` more.
- Visual `<S-Left>`/`<S-Right>` — promote/demote every ATX heading in the
  selection, non-heading lines untouched.
- Levels clamp to 1..6; h1 cannot promote, h6 cannot demote; `<S-Left>` with
  no heading above is a deliberate no-op (no fallback to the word motion).
- Heading syntax is ATX only (`^#+%s` — `#hashtag` without a space is not a
  heading); the rest of the line (incl. multibyte text) is preserved; the
  cursor keeps its position on the heading text.

Shift+arrow keybinding conflicts:

- No global or plugin mapping of `<S-Left/Right/Up/Down>` exists (full
  `maplist()` scan in normal config, plain and markdown buffers — only ours,
  buffer-local).
- nvim 0.12 parses the legacy modified-arrow codes (`CSI 1;2D/C/B`, what
  terminals send for shift+arrows) natively, also without any terminfo or
  kitty-protocol negotiation — verified with raw pty bytes.
- Inside zellij 0.46 (the environment here: Ghostty → zellij → nvim): zellij
  pushes `CSI > 1 u` (disambiguate) to the host. Per the kitty keyboard
  protocol spec, arrows with modifiers keep their legacy `CSI 1;2D/C/B`
  encoding under that flag. A functional test with the full config inside a
  real zellij session confirmed `<S-Down>` inserts the heading, `<S-Left>`
  promotes, `<S-Right>` demotes, and visual `<S-Right>` demotes the selection
  — i.e. the mappings work inside zellij with a kitty-protocol host terminal.
  (`support_kitty_keyboard_protocol false` is *not* needed; with a host that
  never answers the protocol queries it even swallowed all pane input in
  nested-pty tests. Also: in kitty-protocol form, shifted arrows are
  `CSI 1;2D` — codes like `CSI 68;2u` are shift+`d`, not shift+Left.)

Tests: headless module suite (`/tmp/opencode/markdown-test.lua`, 43 checks —
template core incl. Windows paths/quotes/schemes, clipboard paste in normal
and visual mode, heading insert/shift, clamps, multibyte) and an end-to-end
pty suite with the full config and real key codes
(`/tmp/opencode/markdown-e2e.py`, 16 checks — S-Down/S-Left/S-Right in insert
mode, insert-mode continuation, body-text shifting, limits, visual shifting,
`<leader>np/nP` normal + visual, mapping presence, plain `<Left>` unaffected).

## AI Advanced Paste via opencode (2026-11-13)

Port of the PowerToys "Advanced Paste" custom actions to
`lua/aipaste.lua`, running text transformations on a selection through the
`opencode` CLI. The six prompts from `/tmp/settings.json` are ported verbatim
into `aipaste-prompts.yaml` (`\r\r` → blank line, `\r` → newline); the
"semantic lines" action's fixed 80-character width is parameterised with a
`{textwidth}` placeholder. New actions are added by appending to the YAML
(`name`/`desc`/`key`/`output` plus a block-scalar `prompt`) — the parser is a
minimal YAML subset (top-level list of maps, one block scalar per item),
cached with mtime invalidation, and tolerates `- ` bullet lines inside the
prompt text. Placeholders: `{text}` (the selection; every prompt ends with
`--- TEXT ---\n{text}`), `{language}` (buffer filetype, "plain text" when
empty) and `{textwidth}` (buffer textwidth, 80 when unset).

Mappings (which-key group `<leader>z` "AI paste"; the action characters come
from the YAML `key:` field):

- `<leader>z{key}` — visual: apply to the selection; normal: operator
  (`<leader>zfap` professionalizes a paragraph, `<leader>zfiw` a word).
- `<leader>zz` — Telescope action picker (also offers a custom-query entry);
  a selection active when the picker opens survives the round trip.
- `<leader>zM` — Telescope model picker (`opencode models`), annotated
  `local` / `KIT` (internal `kit/*`) / `free` (`opencode/*-free`) / `hosted`;
  the current model is marked. Selection is stored in `vim.g.aipaste_model`.
- `<leader>za` — custom query via `vim.ui.input` (visual: the selection is
  captured before the input box opens; normal: a `g@` motion follows).
- `<leader>zr` — toggle running-session mode; `<leader>z?` — status.

Commands: `:AIPaste [name]` (visual selection, `'<,'>` range, or paragraph
around the cursor; no name → picker), `:AIPasteCustom {query}` (also with a
range), `:AIModel [id]`, `:AIPasteSession [on|off]`.

Output modes per action: `replace` (selection replaced, head/tail of the
first/last line preserved, single-line results may collapse the range),
`below` (result inserted under the selection), `float` (result in a centered
popup, closed with `q`/`<Esc>`).

Backend: `opencode run --format json` (jsonl events; the `part.text` of all
`type=="text"` events is concatenated) with `-m <model>`, default
`kit/kit.glm-5.3-flash` (fast KIT-internal model). Standalone runs are started
`--archived` so they stay out of the session lists; session mode (`<leader>zr`)
instead continues the newest session of this folder/repo (`opencode session
list --format json`, preferring a session whose `directory` equals the cwd).
`vim.g.aipaste_timeout` (default 180 s) kills hanging runs — nvim reports its
own timeout kill as exit code 124, which is shown as a timeout. Errors
(nonzero exit, timeout, empty model output, missing/corrupt prompts file) are
reported via `vim.notify` and never touch the buffer; a buffer closed or
selection edited while running falls back to the popup.

Tests: headless module suite with a fake `opencode` binary
(`/tmp/opencode/ap/run-tests.sh` → `/tmp/opencode/ap/aipaste-test.lua`,
60 checks — YAML parsing incl. verbatim action names, completer filtering,
argv construction (`--format json`, `--archived` vs `-s <session>` with
cwd-matching preference, model flag, single prompt argument), placeholder
substitution, replace/below/float application, multi-line collapse,
snapshot-changed and buffer-closed fallbacks, exit-1/empty/timeout error
paths, session-list failure fallback, missing prompts file, operator `'[`/`']`
marks) and a full-config pty end-to-end suite (`/tmp/opencode/ap/e2e.py`,
27 checks — visual `<leader>zf`, operator `<leader>zfiw`, `<leader>zd` float
round trip, `:AIPasteCustom` paragraph and `:'<,'>` range, `:AIPaste name`
with a line range, `<leader>zM` model selection, `<leader>zz` picker on the
paragraph, session mode using `-s`, `<leader>z?`). One real smoke run against
`opencode` with `kit/kit-local-for-opencode` applied a spelling fix
(`/tmp/opencode/ap/smoke.lua`). Two quirks surfaced by testing:
`a[i], a[i] = x, y` lost the model argument (Lua's unspecified multiple
assignment order — both indices evaluated before assigning), and `vip` inside
picker callbacks leaves the mode change deferred, so the paragraph range is
now computed directly instead of via `vip` + `mode()`.

## Math / image preview via the kitty graphics protocol (2026-11-13)

`vim/standalone/` (the shell/`standalone.lua` LaTeX preview) is replaced by
`lua/mathpreview.lua`, which renders whatever is under the cursor with real
compilers and shows the result as a floating image via the kitty graphics
protocol (Ghostty-native; zellij re-encodes it into DCS passthrough chunks).
Images are placed next to the cursor and cycle through the four corners with
`<leader>yc`; a near-fullscreen mode uses the window bbox.

- `<leader>yp` — preview under the cursor; `<leader>yf` — fullscreen;
  `<leader>yc` — cycle corner (UR→LR→LL→UL, upper right is the default);
  `<leader>yC` — clear; `<leader>y+/``-` — zoom the preview in/out;
  `<leader>yt` — toggle auto-preview (which-key group `<leader>y`
  "preview"). `:MathPreview`, `:MathPreviewFull`, `:MathPreviewCycle`,
  `:MathPreviewZoom <n>` back the mappings.
- Subjects: LaTeX inline `$…$` / `\[…\]` / `\(…\)`, `$$…$$` blocks, math
  environments (`align`, `equation`, …, incl. tikzpicture via the user's
  `~/conf/tex` preamble — `greek.sty`, `tikz.tex` are always loaded, extra
  lines via `vim.g.mathpreview_preamble`); Typst `$…$`; python `c**2` /
  julia `c^2` one-liners converted to LaTeX; markdown; file paths under the
  cursor — png/jpg/gif/webp/bmp shown scaled up (`vim.g.mathpreview_raster_scale`,
  default 5) and centered in fullscreen, svg via rsvg-convert, pdf pages via
  ghostscript, csv/tsv rendered as a LaTeX tabular.
- Pipeline: latex → `env TEXINPUTS=<texdir>: xelatex -interaction=nonstopmode
  -halt-on-error` → pdf → (`gs -sDEVICE=bbox` in fullscreen mode) →
  `gs -sDEVICE=pngalpha` at density `72*(cell_h/12)*zoom` (zoom default 2.0,
  `vim.g.mathpreview_zoom`) so the PNG has `zoom` pixels per screen pixel;
  the result is composited over a white background at
  `vim.g.mathpreview_bg_alpha` opacity (default 0.9 since 2026-11-14, very
  slightly transparent; 0 skips the composite). The compiled PDF is cached in
  the preview state, so
  zoom changes re-run only gs. Compile failure triggers one retry with a
  minimal preamble (greek/tikz extras can clash). Only the latest render
  proceeds; results of superseded requests are dropped. Delete-all, the
  previous image id delete, placement clears, transmit and place go out as
  ONE atomic write — exactly one image is ever visible.
- Instant states (all pre-generated with ImageMagick at setup, no LaTeX):
  an hourglass icon replaces the previous image the moment a render starts;
  a bug icon (plus a short "LaTeX: <first error line>" hint rendered from
  out.log via `convert label:`) appears when a compile fails; leaving a math
  subject swaps to a dim Σ idle icon which is removed entirely after
  `vim.g.mathpreview_idle_timeout` seconds (default 5, 0 = keep) unless a
  new subject is previewed meanwhile.
- Placement: cursor-anchored CUP + `a=p,i=…,q=1,C=1,X=…,Y=…` so the image
  follows scrolling without redrawing; the corner index is session-global
  (`M._corner`, resets only on restart) and survives re-renders.
- Auto-preview fires on `CursorMoved`/`WinEnter`/`CursorHold` (on by
  default, `<leader>yt` / `vim.g.mathpreview_enabled` to toggle), silently
  deduping by subject key + window: staying inside the same subject does
  nothing, moving into a different one renders instantly, moving out shows
  the Σ idle state.
- Output goes through a nonblocking chunked writer to `/dev/tty` (fallback
  stdout): nvim 0.12's AppImage splits TUI and Lua server, the server has no
  controlling terminal and inherits a nonblocking stdout, which used to
  truncate large transmits (the fullscreen stall). The queue re-queues
  partial writes and retries on EAGAIN.
- Terminal cell size (needed for px-accurate placement) is queried with
  `CSI 16t` from a short-lived child process (`io.popen` blocks nvim's event
  loop, so the child can not race the TUI for the response; the child
  reopens the tty by name because nvim's inherited stdin is O_NONBLOCK and
  runs the reader under `timeout --foreground` — without it `dd` lands in a
  background process group, gets SIGTTIN-stopped and silently reads
  nothing, which also made hovering CSV paths sit dead for >1 s). The
  result is cached until `VimResized`; fallback 10×20; override via
  `vim.g.mathpreview_cell = {w, h}`. Note: zellij's input router forwards
  the query outward reliably but delivers responses back only
  intermittently, so inside zellij the fallback or the override may apply —
  verify visually and set the override if the zoom is off.

Tests: headless module suite with fake compilers/spy bin
(`/tmp/opencode/mp/test-module.sh`, 216 checks — subject detection,
expression conversion, table parsing, document assembly, corner/fit math,
emit framing, dedupe, toggle/clear, icon states, zoom re-render from the
cached pdf, idle-state machine, timer cancellation); full-config pty
end-to-end (`/tmp/opencode/mp/e2e.py`, 63 checks — real CSI 16t round trip,
transmit/place/CUP through the real TUI, corner cycle with persistence,
single-image atomicity, fullscreen, clear, CursorHold auto preview,
toggles, WinEnter/CursorMoved triggers with real keys, Σ idle + teardown,
split-window re-placement); a real-tools smoke run (real
xelatex/gs/typst/rsvg-convert/convert, greek.sty,
`/tmp/opencode/mp/smoke.py`, 35 checks — LaTeX/markdown/typst/python/julia/
csv/png/jpg/svg/pdf/full-mode renders with plausible dimensions, bg-alpha
compositing, failure/hint path, zoom-without-recompile); a real-tools pty
run (`/tmp/opencode/mp/full-pty.py`, 19 checks — fullscreen vector+raster
placement byte-aligned to the real pty, no-ft responsiveness, CSV hover in
the TUI); and a zellij e2e (`/tmp/opencode/mp/zj-e2e.py`, 13 checks —
session reachable behind zellij, cell query, cycle, no freeze, clear).
Its old graphics assertion also accepted DCS 26661 session metadata, which is
not evidence of image transmission; that assertion was insufficient.
Testing quirks: nvim's TUI consumes `CSI 16t` responses
before any `vim.on_key` handler (hence the child-process query);
`vim.on_key` callbacks don't fire during `vim.wait`; a `vim.on_key`
collector registered without a namespace id must be removed with the
*returned* id; `nvim`'s spawned job processes share the foreground process
group (a plain `timeout dd` in a shell test gets SIGTTIN-stopped and
silently reads nothing); the config keeps the column on `N G` (motions in
tests must be absolute); with `updatetime=100` the auto preview re-renders
~100 ms after a clear, so tests that assert cleared state must disable auto
first; `nvim_win_set_cursor` via RPC does not fire `CursorMoved` — tests
must use real keys or `nvim_exec_autocmds`.

## CSV ftplugin warnings (2026-11-13)

Opening a CSV file printed "CSV Syntax:Invalid column pattern, using default
pattern …" twice. Root cause chain: lazy.nvim loads `csv.vim` on
`FileType` — the builtin `filetypeplugin` runs first (csv.vim not yet on the
runtimepath) and nvim 0.12's *own* minimal `ftplugin/csv.vim` sets
`b:did_ftplugin`; lazy then loads the plugin and re-fires `FileType`, but
chrisbra's ftplugin bails on the `b:did_ftplugin` guard — so it never ran at
all (no `b:col`, no delimiter init, no `:CSVTabularize`), and its syntax
script warned on both event fires. Fix: a `FileType csv` autocmd in
`init.lua` (registered after lazy's handler) that, once per buffer, clears
`b:did_ftplugin` and re-sources `ftplugin/csv.vim` via `nvim_buf_call`.
Verified: no warnings, `b:col`, delimiter detection, `:CSVTabularize` and
ftplugin mappings all work, non-csv buffers unaffected.

## Advanced Paste: final-result isolation and proofreading (2026-11-13)

The user's default model remains `kit/alias.medium-local`. The missing `end`
in the operator-mapping factory is restored; `tests/startup.lua` checks all Lua
modules parse, and `tests/startup_config.py` opens Markdown, TeX and CSV with the
real configuration.

The old JSONL parser concatenated every assistant text event, including interim
deliberation. It now accepts only a completed final step (`step_finish` reason
`stop`) and extracts a request-nonce-bound JSON result envelope. Only its `text`
field is applied. Reasoning/tool/intermediate events, errors reported with exit
code zero, truncated streams, wrong nonces and malformed/empty results leave the
buffer unchanged. Legitimate Unicode, indentation, code fences and trailing
newlines in the result are preserved. This validates the transport, not the
linguistic correctness of whatever a model puts inside the result.

`Correct Grammar and spelling` is available in the picker, through
`:AIPaste Correct Grammar and spelling`, and on `<leader>zg` (selection or
operator). Its prompt retains all eleven proofreading rules, including minimal
intervention, names, German conventions, literal content, Unicode and original
structure; the clarified time convention is `HH:mm`.

The optional prompt-file `system:` scalar is a real system persona, not a user
prompt prefix. It uses a temporary project-local OpenCode agent with all tools
denied; neither the user's project/global settings nor default model is edited.
The subprocess cwd and `PWD` are aligned for agent discovery, and temporary
configuration is removed on success, failure or spawn error.

OpenCode v2.3.0 cannot apply such a temporary agent to an existing session:
continuation looks up agents in the session's project and can retain a missing
agent reference even when selection fails. Persona actions therefore explicitly
refuse continuation rather than damage a running session or silently drop its
context. Use `:AIPasteSession off` for proofreading. Existing non-persona actions
retain their session behavior.

Persistent verification: `tests/aipaste_output.lua` (89 mocked checks),
`tests/proofreading_prompt.py` (12 static policy checks), startup tests, and the
opt-in `tests/proofreading_live.lua` (two synthetic English/German cases through
the actual action and unchanged default model). The live cases passed exact
minimal corrections while preserving proper names, mathematical Unicode and
emoji; this small sample is not a general model-quality guarantee.

## MathPreview: image ownership and replacement (2026-11-13)

The lingering hourglass/Sigma/content images were a real protocol bug, not
terminal-query timing: `a=p,d=A` is a placement action, not a deletion. Also,
repeated placement without an explicit placement ID creates additional copies.
All display transitions now share one ownership-aware replacement path with a
stable placement ID, valid `a=d,d=i/I,i=...` deletes, and preview-owned image
IDs. Clear and exit no longer delete every other application's terminal images.

Clear, leaving a subject and idle teardown invalidate pending render callbacks.
Repeated movement within a still-compiling subject does not spawn more
compilers; separate per-render directories prevent superseded processes from
overwriting the active output. Cached icon data is only retransmitted after it
has actually been freed. The output queue preserves complete graphics-command
boundaries between units and retries partial writes in order; a logical
replacement operation is not assumed to be an atomic OS write.

`tests/mathpreview_protocol.lua` uses an independent protocol state model:
transmission, placement identity, data lifetime, unrelated images, rapid
transitions, error states, cached re-placement and clear during compilation.
The corrected lifecycle passes all twelve scenarios; the original module fails
all twelve. These persistent semantic tests supersede the earlier transient
`/tmp` tests and their inadequate string-only assertions.

## MathPreview: framed cards and buffer-centered fullscreen (2026-11-13)

Content, hourglass, Sigma, bug and error hints share a single composited PNG
card: 12 px internal padding, a 1 px rounded border (radius 8 px), the existing
40%-opaque white body, and a one-cell external margin. The default border
follows `FloatBorder` when available, otherwise muted `#7f8c9f`.

Settings: `vim.g.mathpreview_padding`, `mathpreview_border_width`,
`mathpreview_border_radius`, `mathpreview_border_color` and
`mathpreview_margin` (external margin in cells). Border and padding are drawn
at display pixel size, so raster upscaling does not stretch them. A rounded
mask clips content as well as the backdrop, including when padding is zero.

All fullscreen subjects are centered in the active split's buffer-text
viewport, excluding sign/number/fold columns, winbar and statusline. Frame and
margin are deducted before fitting. Oversized corner vectors are also fitted
inside that budget. The public `vim.g.mathpreview_cell` override now actually
bypasses the terminal query and cache (`{width, height}` or `"WxH"`).

Verification: fourteen layout scenarios with real Neovim split windows and
mocked compilers, including a winbar origin check against the first rendered
buffer character; thirteen protocol/lifecycle scenarios; and seven real
ImageMagick pixel checks for exact inset, body opacity, border opacity,
unaltered content and transparent rounded corners.

## MathPreview: measured compile speed and native cell size (2026-11-14)

Profiling the real pipeline showed the wall time of an uncached preview was
2.2 s above the sum of its compiler commands. The culprit was
`fn.exepath()`: ~150 ms per TeX engine call on this texlive 2025 install,
evaluated up to four-plus times per preview (compile key, render key, and the
completion-callback recheck). Engine executables are now resolved once per
session; the cheap `fs_stat` file signature stays live, so a same-path
texlive upgrade still re-keys the compile cache, and a vanished binary
re-resolves. `M._clear_engine_cache()` forces re-resolution.

The render pipeline itself is lighter: `g:mathpreview_preamble_mode` (default
`auto`) selects a minimal standalone pdfLaTeX preamble for known-safe ASCII
subjects (allowlist-based; unknown macros, Unicode, TikZ and personal
preamble always route to full XeLaTeX), retrying once with full XeLaTeX only
for recoverable log signatures. Compiled PDFs are cached per subject
(`mathpreview_cache_size`, default 8, 0 disables) and re-validated against
the `-recorder` out.fls dependency stats, so editing `greek.sty` in place
invalidates while unrelated texdir changes do not.

Cell size is now read natively via a `TIOCGWINSZ` ioctl on fd 0 (the
reliable path for the detached AppImage nvim TUI, which deterministically
consumes `CSI 16t` responses). The child query remains a bounded fallback
(`mathpreview_query_timeout`, default 0.1 s, two attempts), and the public
`mathpreview_cell` override precedes both.

Serial benchmark (warm n=10 uncached renders + n=10 cached zoom rerenders
per fixture, first sample excluded, real compilers, `tests/results/final-*`):

| fixture | baseline | candidate full | candidate auto |
|---|---:|---:|---:|
| simple | 2646 | 2539 | **1097** |
| table-safe | 1809 | 1546 | **1022** |
| aligned | 2931 | 2535 | **1081** |
| greek-unicode | 2675 | 2517 | 2557 |
| tikz | 3806 | 3096 | 3413 |
| typst | 458 | 395 | 449 |

(auto routes greek-unicode/tikz to full XeLaTeX by design.) Cached zoom
rerenders no longer compile and now cost 140–200 ms including the composite.
The framed card costs ~25–35 ms more per render than the old plain background
composite (`convert` stage 49–91 ms vs 22–57 ms) — the visual trade-off is
documented, not hidden. Command stages now account for the wall time within
~10 ms; residual gap eliminated.

Evaluated and rejected: generating the three icons in one ImageMagick
process. IM6's multi-output argument parsing is unreliable with mixed
`-write`/`+write` (rc=0 but missing files in testing), the win is ~90 ms once
per session or style change (icons are style-memoized), and warm renders
never pay it.

Zellij 0.46 integration notes (measured with pty probes): it probes the outer
terminal with `_Ga=q` capability queries (a real kitty answers `OK` even for
a nonexistent image id — the decoder now follows the spec), then re-emits
application PNGs as its own `f=32,o=z` zlib raw-pixel stream with renumbered
ids in its internal 2000000000 range, translating deletes back. It re-bases
placements onto its own tracked pane cursor, which measured one cell off
diagonally from the real cursor; the module cannot compensate, the plain
real-pty suite pins the exact position, and the Zellij scenario requires
delivery within one cell with the offset printed. The fake terminal decoder
gained the corresponding f=24/f=32 `t=d` (+ `o=z`) receipt path.

Verification: 47 speed scenarios (engine selection, fallback classification,
fls cache validity, bounded eviction, engine-identity memoization red-proved
against the frozen baseline), 13 protocol, 15 layout, 7 real pixel checks,
8 offline suites via `tests/run.py`, real-pty suites (sim 10, real 8, real
through Zellij 9) and serial benchmarks with per-run compiler-count
assertions (`bench_mathpreview.py --pipeline-only`).

## MathPreview: web renderer, hourglass placement fix, card alpha (2026-11-14)

**Fast web rendering path.** Plain LaTeX subjects (not tables, not TikZ) can
now render through node + MathJax instead of a real TeX compile:
`g:mathpreview_engine` selects `auto` (default; web first after an existing
tex-cache hit, loud web failure → exactly one real TeX attempt), `web`
(always web; failure shows the bug icon) or `tex` (the untouched original
pipeline). The renderer is `web/mathweb.js` (mathjax-full, `AllPackages` minus
the silent-failure `noerrors`/`noundefined` packages, **physics added
explicitly** — `\qty`, `\dv`, `\grad`, vector macros all work; parse errors,
unknown macros and unknown environments fail LOUDLY so `auto` can fall
back). It emits a standalone SVG (`fontCache: "local"`), sized from the
MathJax viewBox (thousandths-of-em), rasterized by `rsvg-convert` and then run
through the same card composite. The SVG is cached zoom-independent (it is
vector), so zoom re-renders re-run only rsvg + composite — never node.

Measured (warm uncached medians, `tests/results/webpilot-{tex,web,auto}.md`):

| fixture | tex | web | auto |
|---|---:|---:|---:|
| simple | 999 | **565** | 617 |
| aligned | 1221 | **629** | — |
| greek-unicode (custom greek.sty macros) | 3020 | fails loudly (by design) | 4530 (tex fallback) |

Caveats by design: MathJax is an approximation — no `\usepackage`, no TikZ,
no personal macros, so unknown-macro/Unicode-heavy subjects pay a ~0.5 s
failed web attempt before the TeX fallback in `auto` mode. The LaTeX preamble
settings do not apply to the web path. `M._clear_web_cache()` drops the SVG
cache.

**Hourglass misplacement fix.** `_place_seq` used to skip the forward CUP
whenever `cursor_cell()` (`screenpos`) transiently returned row 0 — the
placement then landed at the terminal cursor instead of the computed corner
(the equation itself near the top-left = the reported "inset from upper-left"
hourglass; it jumped to the right spot once the real image's placement ran
with a resolvable cursor). The forward CUP is now emitted unconditionally
(the placement target derives from window geometry, never from the cursor);
only the cursor-restore CUP stays conditional. `M._last_place` records the
last placement for diagnostics. Red-proved against the frozen baseline
(speed suite `place_seq always emits the forward CUP`).

**Card transparency.** The card body default was 40 % opaque white; the
pre-card design had no body at all, so the card read as a solid white slab.
The default is now `g:mathpreview_bg_alpha = 0.9` (very slightly transparent,
frame/border unchanged); 0 still means a fully transparent body.

verification: speed suite grew to 57 scenarios (web engine switch, delimiters
stripping, loud-failure fallback, cached-svg rerender, invalid-engine
warn-once, forward-CUP red-proof); a real-pty scenario drives the REAL
node+MathJax pipeline end to end (correct corner, zoom re-render without
node); `tests/web_smoke.lua` (run.py suite #5) exercises the real web render
in headless nvim; real-pty suites now sim 10 / real 9 (incl. web) / through
Zellij.

## Svelte syntax highlighting (2026-11-16)

`.svelte` files previously opened with no highlighting (and even `:setf
svelte` alone would not help — no svelte treesitter parser was installed, and
neither were the js/css/html parsers that svelte's `injections.scm` needs for
the embedded `<script>`/`<style>` blocks).

- **Parsers installed** (compiled with gcc like the existing ones in
  `~/.local/share/nvim/site/parser/`): `svelte`, `javascript`, `html`, `css`
  (ABI 14/15, revisions pinned by `nvim-treesitter/lua/nvim-treesitter/
  parsers.lua` so they match the queries the plugin bundles in
  `runtime/queries/{svelte,javascript,html,css}` — those ship highlights,
  injections, folds, indents and locals). Follow-up the same day: real
  components use `<script lang="ts">` / `<style lang="scss">`, and the
  inherited `html_tags` injection fragment maps those to the `typescript`
  and `scss` parsers — installed those too (`typescript` ABI 14 from
  tree-sitter/tree-sitter-typescript, `scss` ABI 13 from
  serenadeai/tree-sitter-scss), same way.
- **Gotcha for manual parser installs (the actual cause of "still no
  highlighting at all")**: on the nvim-treesitter main branch the queries
  live in the plugin's `runtime/queries/<lang>/` — which is NOT reachable
  through runtimepath (`nvim_get_runtime_file` does not look into an
  `<rtp-entry>/runtime/` subdirectory). `:TSInstall` therefore SYMLINKS each
  language's queries into `~/.local/share/nvim/site/queries/<lang>/`
  (`install.lua:do_link_queries`; the Nov 2 entries there are exactly that).
  Installing only the `.so` leaves the highlight query missing entirely:
  `vim.treesitter.query.get('svelte','highlights')` returns nil, the
  highlighter attaches with nothing to draw, and the buffer shows no
  highlighting anywhere. Fixed by symlinking `svelte`, `javascript`, `css`,
  `typescript` and `scss` into `site/queries/` exactly like the installer
  does. Verified end to end by capturing a real nvim session in tmux
  (`capture-pane -e`): tags/attributes/strings, the injected TS block
  (`type`, `string`, punctuation, `import`/`const` via the javascript
  inheritance) and the svelte `{#each}`/`{@const}` markup all paint with
  colors.
- **Second gotcha — inherited query fragments**: query files `; inherits:`
  fragments that need their own `site/queries/` symlink too. The
  typescript/javascript query chains are `typescript → ecma`,
  `javascript → ecma,jsx`; without `ecma`+`jsx` linked, every generic
  keyword pattern silently disappears — `import`, `from`, `const`, `let`,
  `function`, `class`, `if`, `for`, `return` rendered as plain text while
  type/punctuation captures (defined in the language's own file) still
  worked. Diagnosed by enumerating `query:iter_captures` on a plain `.ts`
  buffer: 15 captures before, 133 after linking `ecma`/`jsx`. Full inherit
  map for the installed languages: svelte→html, html_tags (both linked);
  javascript→ecma, jsx; typescript→ecma; scss→css; html→html_tags.
- **Filetype detection**: `vim/ftdetect/svelte.vim` (`*.svelte → setf
  svelte`, matching `klog.vim`/`uttlog.vim` style). The generic
  `FileType → vim.treesitter.start` hook in `lua/plugins.lua` then starts the
  svelte parser; no plugin config change was needed.

Verification: `tree-sitter parse` on a representative component (script +
markup + style) produces a clean tree with the pinned revision; note that
`vimtex`'s tex highlighter is untouched and tex files still bypass treesitter
per the existing rule in `lua/plugins.lua`.

## Markdown: heading keys, TOC sidebar and terminal preview (2026-11-18)

- **Heading keys:** `<S-Down>`, `<S-Left>` and `<S-Right>` now also work in
  normal mode. Down creates a same-level heading and enters insert mode,
  ready for its title. Placement rules of `<S-Down>`:
  - after a line with text, exactly one blank line separates paragraph and
    heading (one is added, an already-blank line below is reused);
  - on an empty line immediately following another empty line, the heading
    replaces the cursor line instead of adding a line below;
  - on an empty line after text, or on an open heading line, the heading is
    inserted directly below (as before);
  - **closed fold:** the heading goes below the whole folded section
    (separator rules applied to the fold-end line; blank lines *hidden
    inside* the fold are never replaced). An open fold behaves like plain
    text.
  `<S-Left>`/`<S-Right>` on a heading whose fold is **closed** shift every
  heading inside the fold — the same as selecting the fold range in visual
  mode — with the per-heading 1..6 clamp (an h1 inside stays, the rest
  still shift). Works with vim-markdown's `expr` folds and manual folds;
  the fold stays closed afterwards. Bare `###` headings count as headings;
  shifting preserves the bare form and keeps an end-of-line cursor at the
  end. Existing insert/visual mappings remain.
- **TOC sidebar:** `<leader>nt` opens a listed scratch buffer named
  `toc:<filename>`, with parent-directory disambiguation when needed, instead
  of vim-markdown's location list. It appears in the tabline and
  `<leader>fb`; its statusline says `TOC:` and the filename, retaining the
  label even when the name is truncated. `<CR>` jumps to the source heading;
  `q` closes the sidebar. Fenced code is skipped. The plugin's `:Toc`,
  `:Toch` and `:Tocv` commands remain available.
- **TOC placement and empty files:** the sidebar opens on the **left**
  (like `<leader>nn`'s netrw sidebar) with **no line numbers**. It opens for
  every markdown buffer, including files without headings — the buffer then
  shows the hint `(no headings found)` and refills as soon as a heading
  appears. The startup auto-open no longer requires headings either. The
  sidebar's initial width autofits to the longest entry but is **capped at a
  third of the terminal width** (and at the 80-text-column reserve below), so
  long headings cannot open a huge sidebar; resize the window manually to go
  wider — a later refit only re-applies the fit when the TOC content changes.
- **Live TOC updates (no save needed):** the source buffer is attached with
  `nvim_buf_attach` (`on_lines`/`on_reload` — covers typing, undo, API edits);
  each change restarts a per-TOC debounce timer (`vim.g.markdown_toc_debounce`
  ms, default 250, minimum 50) before a rebuild. Rescans happen in ≤500-line
  batches that yield to the event loop between `vim.schedule` steps, so even
  25,000-line files stay responsive. Only *changed* snapshots are published
  (a body edit that merely moves heading line numbers neither rewrites the
  TOC nor resizes the window), and every edit/close increments a generation
  that cancels in-flight scans — a stale partial scan can never replace
  newer contents. There is deliberately no size cutoff: large buffers keep
  updating live, just batched.
- **Startup:** `nvim file.md` opens the TOC automatically (hint line for
  files without headings), leaving focus in the Markdown window. The sidebar
  autofits (at most a third of the terminal) while reserving
  at least 80 **text** columns in the source, excluding number/sign/fold
  gutters; startup skips it if the terminal cannot fit that plus the minimum
  20-column sidebar and separator. With the current four-column source
  gutter, this needs at least 105 terminal columns.
- **Exit:** closing the last non-TOC window/buffer quits Neovim when only TOC
  windows remain. It uses ordinary `quitall`, not a forced quit, so unsaved
  buffers are not discarded.
- **Symbol outline (tagbar replacement):** **aerial.nvim** now provides the
  tagbar functionality for all file types, on the old keys — `<leader>nB`
  toggles the outline with the cursor staying in the source (old
  `:TagbarToggle`), `<leader>nb` opens it and jumps into the window (old
  `:TagbarOpen j`). It opens on the **right** and its width is capped at a
  third of the terminal, like the TOC sidebar. Symbols come from treesitter
  (everything with a parser: Python, Lua, C, Rust, …) or LSP when running.
  Inside the outline, aerial's defaults match the TOC habits: `<CR>` jumps
  to the symbol, `q` closes, `h/l`/`zo/zc` fold the tree, `{`/`}` and
  `[`[`/`]`]` navigate. The plugin is lazy-loaded on those keys or its
  `:Aerial*` commands. Note aerial's bang is inverted vs tagbar:
  `:AerialToggle!` keeps the cursor, plain `:AerialToggle` jumps.
- **Preview:** in a Zellij environment, `<leader>sP` renders the current
  on-disk file with `mdcat --ansi <file> | less -R` in a new right-hand
  Neovim terminal buffer and **moves focus into it** (terminal insert mode,
  via the existing `BufEnter term://*` rule plus an explicit `startinsert`).
  It does not create a Zellij pane/tab or launch zathura. Outside Zellij,
  the existing zathura PDF-preview action is unchanged. `mdcat` and `less`
  must be on PATH; `--ansi` preserves styling through the pipe.

Implementation/testing notes:

- The terminal needs `vnew`, not `vsplit`: a plain split displays the same
  buffer twice, and `jobstart(..., {term=true})` would turn the source into
  the terminal in both windows.
- TOC statuslines use a buffer marker consumed by `lua/statusline.lua`,
  without per-window option overrides. Correction to the earlier diagnostic:
  `vim.o.statusline` reads the current window's effective value; it does
  **not** demonstrate that setting `vim.wo[win].statusline` changes the
  global default. Inspect `vim.go.statusline` or the API's global scope.
- TOC buffers keep their creation-time names. Renaming an already named
  buffer can leave an extra buffer holding its previous name.
- `:q` can hide a source without unloading it, so the auto-exit rule watches
  `QuitPre` as well as `BufUnload`. A `v:exiting` guard avoids recursive
  `quitall` during teardown.
- Normal-mode heading insertion queues `a` at the front of typeahead so the
  next characters follow the prefix. Mode-sensitive `nvim -l` tests drive
  complete key sequences rather than expecting insert mode to survive
  between separate `feedkeys` calls.
- Fold tests in `nvim -l` scripts use manual folds (`:{range}fold` creates
  *closed* folds); a real-config test additionally exercises
  vim-markdown's `expr` folds (`zR`/`zc`). `foldclosedend()` of a heading
  line is the first place after its folded section; `foldclosed() < 0` must
  be checked before the double-empty-line rule, or a blank line hidden
  inside a fold could be replaced.
- The TOC live-update path is driven by `nvim_buf_attach` because
  `nvim_buf_set_lines` (API edits) does **not** fire `TextChanged` on this
  0.12-dev build; `nvim_exec_autocmds` fires it synthetically but the
  buffer listener is the honest signal.
- Testing quirk (harness, not product): a full `tmux send-keys` burst
  (all keys in one sub-millisecond batch) mishandles pending typeahead in
  **bullets.vim's `o` → `<Plug>(bullets-newline)` mapping** — the newline
  and typed text end up reordered (`body## Live`). Pacing the keys ~50 ms
  apart reproduces real typing and behaves correctly everywhere.

Verification: `tests/markdown_headings.lua` (40 checks — bare headings,
EOL cursors, double-empty rule, blank-line paragraph separator incl.
insert mode, closed-fold insert after the section with separator reuse and
never touching hidden blanks, recursive fold shifting with per-heading
clamp, open-fold behaviour, virtualedit) and `tests/markdown_toc.lua`
(41 checks — creation/naming, rendering, jumping, statusline incl.
truncation, live updates from API edits incl. debounce window and
rapid-edit coalescing, hint on heading removal, empty-file auto-open,
initial width capped at a third of the terminal (with refit shrinking
back), 25,000-line batched scans that yield to the event loop, stale-scan
cancellation, only-TOC-windows quit rule). The real-config suite
`tests/startup_config.py` gained: real `S-Right/S-Left/S-Down` on a
closed vim-markdown `expr` fold (recursive shift, insert after the
section, fold stays closed), left-side/no-line-number checks, preview
focus assertions (focus in the preview terminal), empty/heading-less/new
markdown startup, and the 100/104/105/120/200-column startup widths
(the 200-column case also asserts the TOC is at most a third of the
terminal). A dedicated real-config block drives the actual
`<leader>nB`/`<leader>nb` keys on a Python fixture: the outline opens on
the right with treesitter symbols, stays within a third of the terminal,
`<leader>nB` keeps and closes without stealing focus, and `<leader>nb`
jumps into the outline. Two tmux
captures with real paced keys confirmed: the live TOC updating while
typing an unsaved heading (with rapid API edits coalescing to one final
snapshot and a full rewrite republishing), and the preview taking focus
(`-- TERMINAL --` mode, `(END)` from less) with the Markdown buffer
unchanged in its own window and the TOC intact on the left. That preview
check simulated `ZELLIJ=1`; it was **not** run inside real Zellij, so an
in-session confirmation remains useful.

## Tab-buffer moves, tabline styling, sc-im and zellij scrollback (2026-12-07)

Four changes from this round; the sc-im keybindings live outside the repo
in `~/.config/sc-im/scimrc`.

### `<C-w>N` / `<C-w>P`: move the current buffer to the next/previous tab

The old `:tabmove ±1` mappings errored (`E475`) at the edges and could not
create tabs. The new `move_buf_to_tab(dir)` in `init.lua`:

- is count-aware (`2<C-w>N` moves two places);
- creates a tab at the edges (`0tabnew` before the first, `$tabnew` after
  the last) and deletes the scratch buffer `tabnew` plants in it;
- has the buffer take over the focused window of the target tab;
- closes the source window afterwards (collapsing its tab when it was that
  tab's only window), then puts focus back on the window that received the
  buffer, so focus follows the buffer.

Implementation traps found while testing: `:tabnew` inserts **after the
current tab**, not at the end — the edge case needs `$tabnew`; and
`:0tabnew`/`:tabnew` give the new tab an empty scratch buffer that must be
deleted or it lingers in the buffer list.

### Tabline styling

Light, mono-friendly styling matching the atom colorscheme: `TabLineFill`
(`#102030` bg / grey40 fg), `TabLine` (same bg, grey50), `TabLineSel`
(`#203040` bg, grey90, bold). `statusline.tabline()` shows `i:name` per
tab (buffer number + tail), a `+` for modified buffers and a thin `│`
divider between tabs; the single-tab buffer branch gets the same
dividers. Verified in a real tmux capture: inactive tabs dim, the active
tab is bold on a slightly lighter blue, dividers separate tabs.

### TOC buffer named once

The TOC statusline previously said `TOC: toc:file.md` — the word appeared
twice. The `TOC: ` prefix is gone; the statusline now shows only
` toc:<file>`, which is also what the buffer is named.

### sc-im viewer: straight into Terminal mode, `q` and `ZZ`

`tableview.lua` now defers `startinsert` (~60 ms) after `jobstart` with
`term=true`, guarded on buffer validity and that the current window still
shows the terminal buffer — `<leader>te` lands directly in
`-- TERMINAL --`.

In `~/.config/sc-im/scimrc` (outside this repo):

- `nnoremap "q" ":q<cr>"` — quits when clean, refuses with
  "File not saved since last change. Add '!' to force" when dirty
  (sc-im has no y/n prompt at all);
- `nnoremap "ZZ" ":x<cr>"` — save and quit.

Mapping syntax matters: the rhs must be **non-recursive** with lowercase
`<cr>`; a recursive `nmap` re-feeds the rhs chars through the normal-mode
map table and errors with "recursive mapping". The scimrc file allows **no
comments** — an inline `#` is a syntax error. Both paths verified in a
tmux session: clean `q` quits and the table (with edits) reads back
through the stub viewer; a dirty `q` refuses; `ZZ` saves, quits and the
change persists on reopen.

### Zellij scrollback editing with colors: baleia + `EditScrollback { ansi true }`

- `baleia.nvim` added to `plugins.lua`, loaded **eagerly** (`lazy = false`)
  — with `event = "VeryLazy"` its `BufReadPost *.dump` autocmd registered
  only after the dump file was already read, so nothing was colorized.
  `opts = { strip_ansi_codes = true }` plus a `BufReadPost *.dump`
  autocmd and a `:BaleiaColorize` command. Pinned at
  `14c279cc7241d97585f8000dfd7dcdbca9fb4458` (lazy-lock.json is
  gitignored).
- `zellij/config.kdl`: all three scrollback binds now pass
  `ansi true` so zellij dumps the scrollback **with** ANSI codes, and
  baleia turns those into real nvim highlights in the editor pane.

KDL parsing trap: on zellij 0.46.0 **and** 0.46.1 an *inline* nested child
block inside a bind (`bind "Alt E" { EditScrollback { ansi true; } }`)
fails with "Failed to deserialize KDL node / valid node terminator" — for
**any** child block written inline, even `EditScrollback { foo; }`, while
the same shapes as *multi-line* blocks parse fine (the config's existing
multi-line `Run "…" { background true }` binds always worked). So the
three binds are written multi-line:

```kdl
bind "Alt E" {
    EditScrollback {
        ansi true
    }
}
```

Verified end to end in a tmux-zellij session: colored terminal output
(`\033[31mRED\033[0m`, `\033[33mYELLOW-LINE`), `Alt E` opens the
`EDITING SCROLLBACK` pane on `/tmp/<uuid>.dump`, baleia strips the escape
sequences and colorizes (red text renders red, yellow yellow), `:wq`
returns and zellij restores the pane. Note baleia **strips** the codes
from the buffer; saving therefore writes a colorless file back, so after
an edit-and-save the restored scrollback shows the edited text without
colors — an inherent trade-off of editing the dump as text.

### Tests

- `tests/startup_config.py` gained four blocks: `<C-w>N`/`<C-w>P`
  (existing target, edge creation both directions, split window on the
  source tab surviving, count), tabline (highlight groups exist, divider
  between tabs, `TabLineSel`/`TabLine` styling, `+` marker), tableview
  (stub viewer opens in Terminal mode without manual `i`), baleia (ANSI
  stripped, at least two colorized extmarks). The markdown TOC blocks
  now also assert the statusline names the TOC exactly once (` toc:…`,
  no `TOC: ` prefix).
- `tests/markdown_toc.lua`: the two statusline checks updated to the new
  single-naming contract (41 checks pass).
- Full `tests/run.py`: **all 11 offline suites pass**.

### Markdown tables widened by the viewer survive the round trip

`render_md` clipped the read-back to the column count of the original
`---` separator row, so a column added in sc-im (data in a column that did
not exist when the table was exported) was silently dropped — sc-im saves
it fine, Neovim threw it away. `render_md` now widens to the widest row:
the added column gets its own `---` separator cell and rows without a
value there are padded empty. Verified end to end: markdown table →
`<leader>te` → header `note` in C1 (string via `<`), `42` in C2 (number
via `=`) → `ZZ` → the buffer shows the third column with its separator
and the value, surrounding text untouched. Regression test in
`startup_config.py` (`markdown table widened by viewer columns passed`).
Note sc-im itself serializes numbers with two decimals (`3` comes back
`3.00`) — that is sc-im's own `.tab` output, not the round trip.

### Markdown tables rendered like table-mode realign

Round-tripped tables now match what table-mode realign writes (chosen
over the fixed `|---|---|` compact style, since table-mode realigns
markdown tables on its own and would rewrite anything else): cells
padded per column alignment (left/right/center from the `:`, `:` colons),
separator dashes filling the whole cell width (`|-------|-------|`), colons
at the cell edges (`|:------|------:|`). For one-character columns this is
the familiar `| a | b |` / `|---|---|`. Columns added in the viewer get a
plain left-aligned `---` column. Verified end to end through sc-im
(existing cell edit + new column): the buffer shows the realign format
and table-mode's auto-align leaves it unchanged.

### Table mode on by default, `<leader>tm` toggle, clean which-key labels

- Table mode now enables itself for every markdown buffer (buffer-local,
  like a manual `:TableModeEnable`; non-markdown buffers unaffected).
  Cost is negligible; the visible behavior changes are table-mode's
  normal ones: `<Bar>` in insert mode jumps to the next table cell, the
  `<up>/<down>/<left>/<right>` cell motions, `a<Bar>`/`i<Bar>` cell text
  objects and auto-align on CursorHold/InsertLeave — also inside code
  fences, since table-mode matches pipe lines anywhere in the buffer.
- `<leader>tm` toggles table mode (lazy `keys` stub, so it works before
  the plugin loads; replaces the plugin's undescribed global
  `<Leader>tm` map).
- The `)` labels in the which-key menu are gone: table-mode maps its
  `<Plug>` targets with plain `nmap`, so which-key derived labels from
  the rhs (`table-mode-sort)`). A `User TableModeEnabled` autocmd now
  re-maps every plugin key with the same `<Plug>` target plus a real
  description (realign, sort, echo cell, delete/insert row+column,
  formulas, motions, cell text objects, tableize, insert-mode `|`). It
  must be registered *before* the auto-enable in `config()` — the first
  `TableModeEnable` fires during config, and an autocmd registered after
  the loop misses it (only a second enable would apply the descs).

### Limitations

- Saving the scrollback editor strips colors from the restored scrollback
  (see above).
- sc-im's dirty `q` refuses with a message rather than prompting; there
  is no y/n prompt to be had in sc-im 0.8.3.
- `<C-w>N`/`<C-w>P` move the buffer into the focused window of the target
  tab; if the target tab has multiple windows the other windows keep
  their buffers.

## Visual-mode which-key: describe bare `<Plug>` rows (2026-12-11)

In visual mode the which-key popups showed bare rows — `a ➜` with no
label, `N ➜ bullets-renumber)`, `x ➜ Markdown_OpenUrlUnderCursor`,
`% ➜ MatchitVisualBackward)` and a `gr ➜ +1 keymaps` group — while every
normal-mode panel was fully described.

Root cause: which-key v3 derives a row's label from
`item.desc`, then from the keymap's `rhs` (so a no-desc `<Plug>` map
shows the plug name plus a stray `)`), and finally — for group nodes
with children but no description — from `+N keymaps`. All offenders were
real keymaps without descriptions that only surface as popups in visual
mode:

- `ga` in visual mode showed blank: the lazy `keys = { "ga", { "ga", mode = "x" } }`
  stub has no desc (buffer-local Lua map, empty rhs); the real
  `<Plug>(EasyAlign)` map that replaces it after load did have one.
- matchit's visual maps (`g%`, `%`, `[%`, `]%`, `a%`) map straight to
  `<Plug>(Matchit…)` targets with no descriptions.
- bullets.vim's `vmap gN <Plug>(bullets-renumber)` (plugin/bullets.vim).
- vim-markdown's `xmap gx <Plug>(Markdown_OpenUrlUnderCursor)` shadows
  the built-in `gx` (which has a description) in markdown buffers.
- the `gr` group node in visual mode contains only nvim 0.12's built-in
  `gra`, so it had no label of its own.

Fixes:

- `plugins.lua`: the EasyAlign `keys` spec now carries
  `desc = "align selection"` on both the normal and the visual stub, so
  the lazy stub is described before the plugin even loads.
- `plugins.lua` which-key `add()` block: display-only virtual
  descriptions (no behavior change) for `gr` ("LSP actions" group label),
  `%` ("jump to matching item"), `g%` ("jump to matching item
  backwards"), `[%` ("previous open group"), `]%` ("next close group"),
  `a%` ("around matching item"), `gN` ("renumber list selection", x)
  and `gx` ("open URL/path under cursor", x).
- `init.lua`: the `<Space>` → `<Nop>` prefix map gets
  `desc = "leader prefix"` (was a blank row in the visual `<Space>`
  panel).

Verified live in tmux: the visual `g` panel now reads
`a ➜ align selection`, `N ➜ renumber list selection`,
`x ➜ open URL/path under cursor`, `% ➜ jump to matching item backwards`
and `r ➜ +LSP actions`. Pressing `%` alone still jumps immediately
(complete mapping, no popup) — expected. All 11 test suites pass.

## Round 4b — AI paste: placeholder-based in-flight redesign

`lua/aipaste.lua` rewritten around a placeholder/marker flow so a running AI
query no longer blocks the buffer, plus a live overview and restore tooling.
`tests/aipaste_output.lua` grew from 89 to 138 checks; all 11 suites pass.

How it works:

- Invoking a non-float action (`zf`, `zF`, `zg`, `zm`, `zs`, `zS`, custom
  query) immediately replaces the selection with a marker like
  `<aipast-3f2a91c0>` (sha256 of text|time|counter, first 8 hex) and runs the
  AI in the background. The original text is kept in the in-memory entry and
  mirrored to `stdpath("state")/aipaste.json` (truncated at each nvim start —
  the in-memory state is authoritative; concurrent nvim instances each keep
  their own session).
- While the run is in flight the buffer stays fully editable. On completion
  the marker is replaced with the result ("replace" actions: in place;
  "below" actions linewise: the marker line becomes the result lines, inline:
  the marker is removed and the result is inserted below the line) and the
  entry records `result_text`/`result_range`. If the marker vanished in the
  meantime the entry becomes "orphaned" and the result is shown in a float
  popup instead. Failures restore the original text ("failed") or fall back
  to the popup ("failed-orphaned").
- New keybinds and commands: `<leader>zc` / `:AIPasteCancel` cancels the
  newest running query (status is set to "cancelled" first, so a late result
  is ignored, then the original text is restored), `<leader>zC` /
  `:AIPasteCancelAll` cancels all running queries, `<leader>zS` /
  `:AIPasteStatus` opens a live scratch overview (`aipaste://status`,
  auto-refreshing, icon per status: ⧗ running ✓ done ↺ restored ⨯ cancelled
  ✗ failed ? orphaned), `<leader>zU` / `:AIPasteRestore` replaces the
  AI-generated text under the cursor with the original text (error message
  when the cursor is not inside generated text; only "done" entries are
  restorable). Float-output actions (`zd`, `zM`) keep the legacy popup path.
- The `<leader>z` which-key panel now lists all four helpers with
  descriptions.

Verified live in tmux with real `opencode run` (kit/alias.medium-local):
replace flow completed and replaced the marker (~3 s), `zU` restored the
original, `zU` outside generated text errors, `zS` rendered the overview
row, `zc` cancelled a running query and ignored the late result, and a
"below" action completed with the marker line replaced by the result lines.
Two observations worth keeping: nvim's `vim.system` timeout kill (SIGTERM)
does not stop opencode promptly — the late callback still fired and the
entry completed correctly, and `<leader>zc` remains the reliable way to stop
a run; and because the store file is session-scoped, other nvim instances
starting meanwhile truncate it (by design — in-memory state is what counts).

## Round 5 — AI paste backward selection and visual-mode panels (2026-12-11)

Two bugs reported after the round-4 redesign.

**Placeholder left the first/last letter of a backward selection.**
`selection_range()` stored `scol` as 0-based-inclusive (`getpos("v")[3] - 1`)
but `ecol` as 1-based-inclusive (== 0-based-exclusive, which is what
`nvim_buf_set_text` wants). Forward selections happen to line up, but the
backward-selection swap exchanged the two columns as if they shared a
convention: selecting `gamma` backwards replaced only `amm`, leaving
`g<aipast-…>a` and finally `ggammaa` after completion — hence the "only in
some cases" impression (only backward selections were broken, and backward
linewise ones were broken differently). The swap now normalizes the columns
(`scol, ecol = ecol - 1, scol + 1`) and linewise selections re-derive the
whole-line span afterwards. The logic moved into a pure `range_from_pos(v, c,
mode, get_line)` hook (`paste._range_from_pos`) with 8 new unit checks in
`tests/aipaste_output.lua` covering forward/backward charwise (single- and
multi-line), forward/backward linewise and single-byte spans.

**Visual-mode which-key panels showed bare "+N keymaps" counts.**
The group specs in `plugins.lua` registered without a `mode`, so which-key
only knew the groups for normal mode and collapsed to raw counts in visual
mode (the round-4 fix had only added descriptions to the visual `g` panel).
Groups that actually have visual-mode children (`<leader>`, `a`, `d`, `e`,
`r`, `S`, `z`, `z`-prefix) now register with `mode = { "n", "x" }`. The
`<leader>z` panel additionally lacked the four round-4 helper keys because
`zc/zC/zS/zU` were mapped `"n"`-only; they are now `{ "n", "x" }` (cancel,
status and restore do not depend on the mode).

Verified live in tmux with real `opencode run` (kit/alias.medium-local):
backward charwise selection of `gamma` produced a marker covering exactly the
word, the result replaced it correctly and `zU` restored the original; the
visual leader panel shows named groups, the visual `<leader>z` panel lists
all action and helper keys, the visual `g` panel is unchanged, and visual
`zU` restores. All 11 offline suites pass (146 checks in
`aipaste_output`).

## Round 6 — Markdown TOC heading keybindings (2026-12-17)

The TOC sidebar now supports the markdown heading keys directly:

- **`<S-Left>` / `<S-Right>` in the TOC** promote/demote the heading on the
  current TOC row in the underlying markdown buffer; in visual mode every
  heading represented by the selected TOC rows shifts. The clamping and ATX
  parsing are shared with the markdown buffer via `markdown.shift_heading_at
  (buf, lnum, delta)` (extracted from the previous local `shift_line`).
- **`<S-Down>` in the TOC** focuses the markdown window on the selected
  heading, calls the existing `markdown.insert_heading_below()` so all its
  placement/spacing/fold conventions apply, and leaves the cursor in insert
  mode on the new heading title in the markdown buffer.
- Refreshes caused by edits made inside the TOC no longer sync the TOC cursor
  to the source window's (unchanged) cursor position; opening the TOC and
  source-window edits still sync as before.

`tests/markdown_toc.lua` gained 9 key-driven checks (normal/visual
`<S-Left>`/`<S-Right>`, TOC cursor retention, `<S-Down>` insertion and focus
in the markdown window). All 11 offline suites pass (`markdown_toc`: 52,
`markdown_headings`: 40). Verified live in tmux with the real config: TOC
normal/visual shifting changed the source headings and TOC indentation, and
`<S-Down>` inserted `# New Heading` below `# Top` with typing continuing in
insert mode in the markdown buffer.

## Round 7 — TOC sections, registers and equalizing windows (2026-12-17)

- `<C-w>=` now goes through `markdown_toc.equalize_windows()` (mapped in
  `init.lua`): TOC windows are temporarily marked `winfixwidth`/
  `winfixheight`, so they keep their current size while all other windows
  equalize normally, then their previous options are restored.
- `<S-Down>` in the TOC now inserts at the end of the current heading's
  section: on the source line just before the next heading, or the last line
  of the file for the final heading. The body text therefore stays with its
  heading instead of being separated by the new heading.
- TOC editing keys operate on whole sections (heading through the line before
  the next heading):
  - `cc` keeps the heading's `# ` prefix, removes its title, focuses the
    markdown buffer and enters insert mode after the prefix.
  - `dd` deletes the section; `Y` and `yy` yank the section (no heading-only
    `yy` copy). `Y`/`yy`/`dd` accept register prefixes (`"a`, `"_`, appending
    uppercase registers) and maintain unnamed/named, `0`/`1` numbered
    registers with linewise type.
  - Visual `d`, `c`, `Y` and `y` operate on all selected headings plus every
    heading's body until the next heading after the selection. Visual `c`
    keeps each selected heading's `# ` prefix, removes titles/bodies, and
    starts typing the first title in the markdown buffer; all visual maps
    leave visual mode.
- Tests: `tests/markdown_toc.lua` grew to 82 checks covering next-heading and
  EOF `<S-Down>` placement, `yy`/named `Y`/`cc`/named `dd`/black-hole delete,
  visual `Y`/`y`/`d`/`c`, register types, and non-equal `<C-w>=` preservation.

Verified live in tmux with the real config: `<C-w>=` preserved TOC width 35
while equalizing the other two windows to 62/61; `<S-Down>` inserted the new
heading after the current body directly above the next heading; named `Y`
stored the complete section linewise; `cc` kept `# ` and typed the new title;
named `dd` deleted the last section into register `b`; visual `Y`/`d`/`c`
operated on complete selected sections and exited visual mode. All 11 offline
suites pass.
