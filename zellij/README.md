# Zellij, with the tmux keys

Requires **Zellij 0.46.0+**, `fzf`, `fd` and `jq`. The existing
`~/.config/zellij/config.kdl` symlink points here; helpers are run from
`~/conf/zellij/`. Start a **new session** to apply the layout and graphics settings.

The prefix is **Ctrl-Space**. Press it, release it, then press the next key.
Uppercase letters below mean **Shift+letter**, just as in `tmux/tmux.conf`.

| Keys | Action |
| --- | --- |
| Prefix, Ctrl-Space | Send Ctrl-Space to the application |
| Prefix, `\|` / `-` | Split right / down (`%` / `"` also work) |
| Alt+Shift+H/J/K/L | Focus left/down/up/right pane, without prefix |
| Alt+Shift+N / P | Next / previous tab (tmux window) |
| Alt+Shift+M | Next pane layout |
| Alt+Shift+O / Z | Previous / next running session, creation order, wrapping |
| Prefix, `N` | **fzf directory picker**, create/switch to a session rooted there |
| Prefix, `S` | **fzf running-session switcher** |
| Prefix, `s` / `w` | Built-in session/tab/pane tree (also fuzzy-searchable) |
| Prefix, `$` | Rename session |
| Prefix, `X` | Confirm, switch to the next session, then kill the old one |
| Prefix, `r` | Validate/reload config (edits also reload automatically) |
| Prefix, `c` / `n` / `p` / `l` | New / next / previous / last tab |
| Prefix, `1`–`9` / `0` | Tab 1–9 / 10 |
| Prefix, `,` | Rename tab; Enter accepts, Esc cancels |
| Prefix, arrows / `o` / `;` | Focus pane / next pane / last pane |
| Prefix, Ctrl+arrows | Resize pane; Esc leaves the prefix mode |
| Prefix, `z` / Space | Zoom pane / next layout |
| Prefix, `x` / `&` | Close pane / tab, **with confirmation** |
| Prefix, `[` | Scroll/search mode: arrows or j/k, PageUp/Down, `/`, n/N, y to copy, q to exit |
| Prefix, `d` | Detach, leaving the session running |

Kill confirmations accept `y` immediately; `n`, Enter or Escape cancel, like tmux.

Zellij's default Ctrl and lowercase Alt bindings are cleared so they do not
interfere with Neovim, shells, fzf, etc.
The single-line status/tab bar is at the bottom; tabs are naturally one-based.
This mirrors the main tmux bindings, not tmux's command language or every stock key.

## Bottom bar

The `compact-bar` alias uses **zjstatus v0.25.0**, pinned in `config.kdl`, instead
of the built-in bar (which hard-codes the branding and parentheses). It keeps the
native compact layout and swap layouts, so the layout shortcuts still work.

The bar has a plain cyan session name, flat numbered tabs on charcoal, a subtle
blue highlight on the active tab, and a Berlin-local clock on the right. A clickable
`N running` callout at the far right opens the native session manager. It counts
the current and detached running sessions, excludes exited/resurrectable sessions,
and refreshes every two seconds. Existing keybindings, including prefix `S` for
the fzf session picker, are unchanged.

There are no powerline arrows or session-name parentheses. Normal mode is hidden;
`PREFIX`, `SCROLL`, etc. appear only while those modes are active. Tab names can
still be clicked to switch. With many tabs, the active tab and nearby tabs stay
visible; `+N` indicates omitted tabs. Formatting/colors are all in `config.kdl`.

**Start a new session** for this alias change to take effect; restarting or
killing existing work is not necessary. Zellij downloads and caches the pinned
plugin from GitHub on first use. If a permission prompt appears, click the
bar and press `y` to approve. Upstream zjstatus requests application-state read,
application-state change and command-running permissions. The only command widget
is the local session counter: `zellij-session.sh count` reads `zellij list-sessions`.
Its click action launches/focuses the built-in session manager. No project commands
or data-server connections are run from the bar.

## Starting from the command line

The Zsh launcher in `shell.zsh` makes plain `zellij` use the current directory's
basename: `cd /path/to/something; zellij` starts a session named `something`.
It shares the directory picker's root tracking and collision handling: the same
directory reuses its session, while different directories named `something` use
`something-2`, etc. Inside Zellij, this switches sessions instead of nesting one.

The launcher is sourced by `zsh/zshrc`. To enable it in an already-open shell:

```sh
source ~/conf/zellij/shell.zsh
```

Invocations with arguments, such as `zellij --session custom`, `zellij attach`,
`zellij action ...` or `zellij --help`, are passed through unchanged. Use
`command zellij` to bypass the launcher deliberately.

## Directory picker

`zellij-session.sh` uses the same roots, depth and exclusions as the tmux picker:
`/mnt/d/val` and `~`, depth 4, no hidden directories, `miniconda3` or `node_modules`.
Edit `ROOTS`/`MAXDEPTH` there, or set `ZELLIJ_FZF_ROOTS` to newline-separated roots.
Escape cancels both pickers without creating or switching sessions.

Session names come from the directory basename (`.`/`:` become `-`). Re-selecting
the same directory reuses its session, including suffixed names; collisions use
`-2`, `-3`, etc. Roots are remembered in
`${XDG_STATE_HOME:-~/.local/state}/zellij/fzf-session-roots/`. Existing untracked
running sessions are matched using their first terminal pane's current directory.
Exited/resurrectable sessions reserve their names but are omitted from switching
and cycling; use the built-in session manager to resurrect them.

## Kitty images and clipboard

`support_kitty_graphics_protocol true` enables **native Kitty graphics** support
(introduced in Zellij 0.45), including pane-aware placement/resizing. There is no
tmux-style `allow-passthrough` setting to add. Use Kitty or another compatible
outer terminal, and run Zellij directly in it, not inside an older multiplexer
that filters graphics. The terminal is queried when Zellij starts, so restart
old sessions after changing this option. Do not force `TERM=xterm-kitty` or force
an application's tmux-only image wrapper; let it detect Zellij's native support.

OSC52 clipboard writes are native too. Clipboard **reading** is left disabled.
Enhanced Kitty keyboard reporting is enabled to distinguish modified shortcuts.

## Checks

```sh
zellij --config ~/conf/zellij/config.kdl setup --check
python3 ~/conf/zellij/test_session.py
python3 ~/conf/zellij/test_statusline.py
```

The helper tests use synthetic directories and mocked commands, not live sessions.
