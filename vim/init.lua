-- =============================================================================
--  Neovim config  (Lua, Neovim-only — replaces vimrc/init.vim)
--  Design goals:
--    * fast startup: markdown / single files load almost nothing
--    * LSP, tex, csv, ... only load when explicitly asked for (:LspStart etc.)
--    * keyboard shortcuts preserved from the old vimrc (see REVIEW.md)
--    * no telemetry or background update checks; networked tools run on request
-- =============================================================================

-- Bootstrap lazy.nvim ----------------------------------------------------------
local lazypath = vim.fn.stdpath("data") .. "/lazy/lazy.nvim"
if not vim.uv.fs_stat(lazypath) then
  vim.fn.system({ "git", "clone", "--filter=blob:none",
    "--branch=stable", "https://github.com/folke/lazy.nvim.git", lazypath })
  if vim.v.shell_error ~= 0 then error("Could not install lazy.nvim; check git/network access") end
end
vim.opt.rtp:prepend(lazypath)

-- Runtime path: this repo holds colors/, syntax/, ftdetect/, UltiSnips/
vim.opt.rtp:prepend(vim.env.HOME .. "/conf/vim")
-- ~/.vim still holds the spell files (plus the old config, harmless)
vim.opt.rtp:prepend(vim.env.HOME .. "/.vim")

-- Python host (needed by UltiSnips) -------------------------------------------
vim.g.python3_host_prog = vim.env.HOME .. "/.venvs/nvim/bin/python"

-- Plugin-side globals (must be set before the plugin loads) --------------------
vim.g.mapleader = " "
vim.g.UltiSnipsExpandTrigger       = "<C-j>"
vim.g.UltiSnipsJumpForwardTrigger  = "<C-l>"
vim.g.UltiSnipsJumpBackwardTrigger = "<C-h>"
vim.g.UltiSnipsEditSplit           = "vertical"
vim.g.snips_author = "jochen.illerhaus@student.kit.edu"
-- vim-markdown
vim.g.vim_markdown_follow_anchor             = 1
vim.g.vim_markdown_math                      = 1
vim.g.vim_markdown_toc_autofit               = 1
vim.g.vim_markdown_frontmatter               = 1
vim.g.vim_markdown_no_extensions_in_markdown = 1
vim.g.vim_markdown_folding_style_pythonic    = 1
vim.g.vim_markdown_fenced_languages = { "c++=cpp", "ini=dosini", "viml=vim", "bash=sh" }
vim.g.vim_markdown_conceal_code_blocks       = 0
vim.g.tex_conceal = "式"
-- bullets
vim.g.bullets_set_mappings             = 1
vim.g.bullets_pad_right                = 1
vim.g.bullets_checkbox_markers         = "✗◐✓"
vim.g.bullets_checkbox_partials_toggle = 1
vim.g.bullets_outline_levels           = { "num", "std-" }
-- medieval (evaluate code blocks in markdown)
vim.g.medieval_langs = { "python=python3", "sh", "console=bash", "zsh", "julia", "R" }
-- netrw
vim.g.netrw_liststyle       = 3
vim.g.netrw_banner          = 0
vim.g.netrw_localcopydircmd = "cp -r"
-- pandoc leftovers must stay off (we use vim-markdown)
vim.g["pandoc#syntax#style#use_definition_lists"] = 0

-- Options ---------------------------------------------------------------------
vim.opt.encoding      = "utf-8"
vim.opt.fileencodings = "utf-8"
vim.opt.showbreak     = "↪\\ "
vim.opt.list          = true
vim.opt.listchars     = "tab:▶‒,nbsp:␣,eol:↲,trail:∙,extends:▶,precedes:◀"
vim.opt.showcmd       = true
vim.opt.mouse         = "a"
-- Clicks/dragging must never place the cursor beyond the end of a line:
-- with 'virtualedit' the default click behaviour lands in virtual space and
-- typing there silently pads the line with spaces. Only past-EOL clicks are
-- clamped to the last character (coladd 0, no virtual space); everything else
-- keeps the default behaviour.
-- NOTE: this needs a Vimscript map-expr: keys returned from Lua callback
-- mappings are dropped for mouse events, and map-expr evaluation blocks
-- direct cursor changes — so actions are replayed as <Cmd> commands. Presses
-- are handled manually (not replayed) because a replayed press gets coalesced
-- away when the first drag motion arrives right after it, which would break
-- the drag anchor.
local K_CMD = vim.api.nvim_replace_termcodes("<Cmd>", true, false, true)
local K_CR = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
local K_ESC = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
local is_visual = { v = true, V = true, ["\22"] = true }

-- executed from <Cmd>: default press/drag behaviour with a clamped position
function MouseClampDo(winid, line, col, kind, mode)   -- luacheck: ignore (v:lua)
  if is_visual[mode] then
    if kind == "press" then
      -- a click leaves visual mode (nvim 0.12 default), a drag extends it
      vim.api.nvim_feedkeys(K_ESC, "n", false)
    end
  elseif kind == "drag" then
    vim.cmd("normal! v") -- a drag starts visual selection from the cursor
  end
  if winid ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(winid)
  end
  vim.api.nvim_win_set_cursor(winid, { line, col })
end

-- byte column of the first byte of the last character (cursor ON the last
-- char instead of in virtual space behind it, which 'virtualedit' would keep)
local function last_char_col(text)
  if text == "" then
    return 0
  end
  return #vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
end

-- executed from <Cmd>: double/triple/... click (default: 2 = word, 3 = line)
function MouseClampMultiClick(count)                  -- luacheck: ignore (v:lua)
  if count % 2 == 0 then
    vim.api.nvim_feedkeys("viw", "n", false) -- select word at the click
  else
    vim.api.nvim_feedkeys("V", "n", false)   -- select line at the click
  end
end

local uv = vim.uv or vim.loop
local last_click = { t = 0, row = -1, col = -1, count = 0 }
local function mouse_clamp(kind, lhs)
  local pos = vim.fn.getmousepos()
  if pos.winid == 0 or pos.line < 1
    or not vim.api.nvim_win_is_valid(pos.winid) then
    return lhs -- off-buffer click (statusline, border, ...): default handling
  end
  local info = vim.fn.getwininfo(pos.winid)
  local textoff = (info and info[1] and info[1].textoff) or 0
  if pos.wincol <= textoff then
    return lhs -- fold/sign/number column: default handling (fold toggling)
  end
  local buf = vim.api.nvim_win_get_buf(pos.winid)
  if vim.bo[buf].buftype == "terminal" then
    return lhs -- terminal buffer: default handling forwards to the terminal app
  end
  local line = vim.api.nvim_buf_get_lines(buf, pos.line - 1, pos.line, true)[1] or ""
  local past = pos.column > #line
  if kind ~= "press" then
    last_click.count = 0 -- a drag interrupts multi-click sequences
    -- NOTE: drags are never replayed: a replayed drag event gets coalesced
    -- away when the next real mouse event arrives right after it (real
    -- dragging!), so in-text drags are emulated like past-EOL drags.
    local col0 = past and #line or pos.column - 1
    local mode = vim.fn.mode():sub(1, 1)
    return K_CMD .. string.format("call v:lua.MouseClampDo(%d,%d,%d,'drag','%s')",
      pos.winid, pos.line, col0, mode) .. K_CR
  end
  -- press: multi-click detection (same cell within 500 ms)
  local now = uv.hrtime() / 1e9
  if pos.screenrow == last_click.row and pos.screencol == last_click.col
    and now - last_click.t < 0.5 then
    last_click.count = last_click.count + 1
    last_click.t = now
    return K_CMD .. string.format("call v:lua.MouseClampMultiClick(%d)", last_click.count) .. K_CR
  end
  last_click = { t = now, row = pos.screenrow, col = pos.screencol, count = 1 }
  -- press: clamp to the last character (a normal-mode cursor cannot sit past
  -- it; with 'virtualedit' the byte col #line would linger as virtual space)
  local col0 = past and last_char_col(line) or pos.column - 1
  local mode = vim.fn.mode():sub(1, 1)
  return K_CMD .. string.format("call v:lua.MouseClampDo(%d,%d,%d,'press','%s')",
    pos.winid, pos.line, col0, mode) .. K_CR
end
function MouseClampPress(lhs) return mouse_clamp("press", lhs) end   -- luacheck: ignore (v:lua)
function MouseClampDrag(lhs) return mouse_clamp("drag", lhs) end     -- luacheck: ignore (v:lua)
vim.cmd([[
  nmap  <expr> <silent> <LeftMouse> v:lua.MouseClampPress("\<LeftMouse>")
  xmap  <expr> <silent> <LeftMouse> v:lua.MouseClampPress("\<LeftMouse>")
  nmap  <expr> <silent> <LeftDrag>  v:lua.MouseClampDrag("\<LeftDrag>")
  xmap  <expr> <silent> <LeftDrag>  v:lua.MouseClampDrag("\<LeftDrag>")
]])
vim.opt.updatetime    = 100                -- fast git signs
vim.opt.termguicolors = true
vim.opt.background    = "dark"

vim.opt.textwidth  = 80
vim.opt.tabstop    = 4
vim.opt.shiftwidth = 4
vim.opt.expandtab  = true
vim.opt.joinspaces = true

vim.opt.completeopt = "longest,menuone,preview"
vim.opt.wildmenu    = true
vim.opt.wildmode    = "list:longest,full"
vim.opt.wildignore:append({
  "*.o", "*.obj", ".git", ".hg", "*.rbc", "*.pyc", "*.zip", "*.gz", "*.bz",
  "*.tar", "*.jpg", "*.png", "*.gif", "*.avi", "*.wmv", "*.ogg", "*.mp3",
  "*.mov", "*~", "tags", "cscope.out", "*.db", "*.pdf", "GTAGS", "GRTAGS",
  "GPATH", ".tmp", "*.exe", "*.lst", "*.gdx",
})

vim.opt.foldmethod    = "marker"
vim.opt.virtualedit   = "all"
vim.opt.spellsuggest  = "fast,10"
vim.opt.spell         = true
vim.opt.spelllang     = "en_us,de_de"
vim.opt.spellfile     = vim.env.HOME .. "/.vim/spell/en.utf-8.add"
vim.opt.spellfile:append(vim.env.HOME .. "/.vim/spell/de.utf-8.add")
vim.opt.dictionary    = "/usr/share/dict/words,/usr/share/dict/ngerman"

vim.opt.number         = true
vim.opt.relativenumber = true
vim.opt.wrap           = false
vim.opt.linebreak      = true
vim.opt.cursorline     = true
vim.opt.hidden         = true
vim.opt.autoread       = true
vim.opt.conceallevel   = 2
vim.opt.concealcursor  = ""
vim.opt.path:append("**")

vim.opt.grepprg = "rg --color=never --vimgrep"

-- active window brighter than inactive ones (replaces vimade)
vim.api.nvim_set_hl(0, "MyNormalNC", { fg = "#b2b2b2", bg = "#2c2c2c" })
vim.api.nvim_set_hl(0, "Normal",     { fg = "#b2b2b2", bg = "#404040" })
vim.opt.winhighlight = "NormalNC:MyNormalNC"

-- Colorscheme (custom, lives in conf/vim/colors/atom.vim)
pcall(vim.cmd.colorscheme, "atom")
vim.api.nvim_set_hl(0, "texMathSuper", { fg = "#d78787", bg = "NONE", default = true })
-- transparent background variant (for tmux panel backgrounds, as in old config):
-- vim.api.nvim_set_hl(0, "Normal", { bg = "none" })

-- filetype / syntax machinery is enabled by Neovim's defaults

-- color column tied to 'textwidth' (ported from old config)
local group = vim.api.nvim_create_augroup("UserConfig", { clear = true })
local function set_color_column()
  local tw = vim.opt_local.textwidth:get()
  local cols = {}
  if tw > 0 then
    cols = { tostring(tw) }
    for c = tw + 20, 2000, 20 do cols[#cols + 1] = tostring(c) end
    vim.opt_local.colorcolumn = table.concat(cols, ",")
  else
    vim.opt_local.colorcolumn = ""
  end
end
vim.api.nvim_create_autocmd("BufWinEnter", { group = group, callback = set_color_column })
vim.api.nvim_create_autocmd("OptionSet", {
  group = group,
  pattern = "textwidth",
  callback = function()
    if vim.v.option_new and tonumber(vim.v.option_new) then set_color_column() end
  end,
})

-- =============================================================================
--  Statusline + tabline: built-in, no plugin (see lua/statusline.lua)
-- =============================================================================
vim.opt.statusline  = "%!v:lua.require('statusline').statusline()"
vim.opt.showtabline = 2
vim.opt.tabline     = "%!v:lua.require('statusline').tabline()"

-- =============================================================================
--  Plugins (lazy-loaded, see lua/plugins.lua)
-- =============================================================================
if not vim.g.lazy_did_setup then
  require("lazy").setup("plugins", {
    root = vim.fn.stdpath("data") .. "/lazy",
    lockfile = vim.env.HOME .. "/conf/vim/lazy-lock.json",
    defaults = { lazy = true },
    ui = { border = "rounded" },
    checker = { enabled = false },   -- no phone-home
    change_detection = { notify = false },
    performance = {
      rtp = {
        reset = false,  -- keep conf/vim & ~/.vim on the runtimepath (UltiSnips, colors, syntax)
        disabled_plugins = { "gzip", "tarPlugin", "tohtml", "tutor", "zipPlugin" },
      },
    },
    install = { colorscheme = { "atom", "habamax" } },
  })
end

-- chrisbra/csv.vim is lazy-loaded by filetype; by the time lazy puts it on
-- the runtimepath, the built-in filetype machinery has already sourced
-- Neovim's own ftplugin/csv.vim (0.12 ships one), which sets b:did_ftplugin
-- and thus makes the csv.vim ftplugin finish early — it never runs, and the
-- syntax script warns "Invalid column pattern ... ftplugin hasn't been
-- sourced". Re-run the ftplugin for this buffer once the plugin is actually
-- loaded (this autocmd is registered after lazy's, so the plugin is there).
vim.api.nvim_create_autocmd("FileType", {
  group = group,
  pattern = "csv",
  callback = function(args)
    if not vim.g.loaded_csv or vim.b[args.buf].csv_ftplugin_ran then return end
    vim.b[args.buf].csv_ftplugin_ran = true
    vim.api.nvim_buf_call(args.buf, function()
      vim.cmd("unlet! b:did_ftplugin | runtime! ftplugin/csv.vim")
    end)
  end,
})

-- =============================================================================
--  Mappings  (keys unchanged from the old vimrc)
-- =============================================================================

-- leader: don't move on space
vim.keymap.set({ "n", "v" }, "<Space>", "<Nop>", { desc = "leader prefix" })

-- quickly reload this config
vim.keymap.set("n", "<leader>cl", "<Cmd>source $MYVIMRC<CR>", { desc = "reload configuration [:source $MYVIMRC]" })
-- key hint popup (replaces <leader>sh WhichKey fallback)
vim.keymap.set("n", "<leader>sh", function() require("which-key").show({ mode = "n", loop = true }) end,
  { desc = "show help for leaderless keys" })

-- --- c: Configuration --------------------------------------------------------
vim.keymap.set("n", "<leader>cv", "<Cmd>setlocal cursorcolumn!<CR>",   { desc = "toggle column highlighting" })
vim.keymap.set("n", "<leader>co", "<Cmd>setlocal spell!<CR>",          { desc = "toggle spell checking" })
vim.keymap.set("n", "<leader>cr", "<Cmd>setlocal relativenumber!<CR>", { desc = "toggle relative line numbering" })
vim.keymap.set("n", "<leader>cw", "<Cmd>setlocal wrap!<CR>",           { desc = "toggle line wrapping" })
vim.keymap.set("n", "<leader>ch", "<Cmd>noh<CR>",                      { desc = "stop highlighting search results" })
vim.keymap.set("n", "<leader>cC", "<Cmd>set conceallevel=0<CR>",       { desc = "disable conceal" })

-- --- spelling / misc ----------------------------------------------------------
vim.keymap.set("n", "ü", "z=", { desc = "suggest spelling [z=]" })
vim.keymap.set("n", "s",  "<Cmd>update<CR>", { desc = "update current buffer from disk" })

-- --- b: Buffer ----------------------------------------------------------------
vim.keymap.set("n", "<leader>bp", "<Cmd>bp<CR>", { desc = "goto previous buffer [<A-P>]" })
vim.keymap.set("n", "<leader>bn", "<Cmd>bn<CR>", { desc = "goto next buffer [<A-N>]" })
vim.keymap.set("n", "<leader>bd", "<Cmd>bd<CR>", { desc = "delete buffer/close file" })
vim.keymap.set("n", "<leader>be", "<Cmd>edit<CR>", { desc = "reload buffer" })
vim.keymap.set("n", "<leader>bT", "<Cmd>vsplit<CR><C-w>w<Cmd>terminal<CR>", { desc = "open new terminal vertical split" })
vim.keymap.set("n", "<leader>bt", "<Cmd>terminal<CR>", { desc = "open new terminal" })
vim.keymap.set("n", "<A-P>", "<Cmd>bp<CR>", { desc = "goto previous buffer" })
vim.keymap.set("n", "<A-N>", "<Cmd>bn<CR>", { desc = "goto next buffer" })

-- --- windows / tabs (unchanged) ------------------------------------------------
for _, m in ipairs({
  { "n", "<A-h>", "<C-w>h", "focus window left" },
  { "n", "<A-j>", "<C-w>j", "focus window below" },
  { "n", "<A-k>", "<C-w>k", "focus window above" },
  { "n", "<A-l>", "<C-w>l", "focus window right" },
  { "t", "<A-h>", "<C-\\><C-n><C-w>h", "focus window left" },
  { "t", "<A-j>", "<C-\\><C-n><C-w>j", "focus window below" },
  { "t", "<A-k>", "<C-\\><C-n><C-w>k", "focus window above" },
  { "t", "<A-l>", "<C-\\><C-n><C-w>l", "focus window right" },
  { "n", "<A-n>", "gt", "next tab" },
  { "n", "<A-p>", "gT", "previous tab" },
  { "t", "<A-n>", "<C-\\><C-n>gt", "next tab" },
  { "t", "<A-p>", "<C-\\><C-n>gT", "previous tab" },
}) do
  vim.keymap.set(m[1], m[2], m[3], { desc = m[4], silent = true })
end
-- move the current buffer to the next (dir=1) / previous (dir=-1) tab page,
-- creating one at the edge when needed (count moves that many places). The
-- buffer takes over the focused window of the target tab; the source window
-- is closed afterwards (closing its tab when it was that tab's only window).
local function move_buf_to_tab(dir)
  local buf = vim.api.nvim_win_get_buf(0)
  local source_win = vim.api.nvim_get_current_win()
  local target = vim.fn.tabpagenr() + dir * vim.v.count1
  local scratch
  if target < 1 then
    vim.cmd("0tabnew") -- new tab before the first
    scratch = vim.api.nvim_win_get_buf(0)
  elseif target > vim.fn.tabpagenr("$") then
    vim.cmd("$tabnew") -- new tab after the last
    scratch = vim.api.nvim_win_get_buf(0)
  else
    vim.cmd("tabnext " .. target)
  end
  vim.api.nvim_win_set_buf(0, buf)
  if scratch then pcall(vim.api.nvim_buf_delete, scratch, {}) end -- drop tabnew's [No Name]
  local dest_win = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(source_win)
  vim.api.nvim_win_close(source_win, false)
  if vim.api.nvim_win_is_valid(dest_win) then -- focus follows the buffer
    vim.api.nvim_set_current_win(dest_win)
  end
end
vim.keymap.set("n", "<C-w>N", function() move_buf_to_tab(1) end, { desc = "move buffer to next tab" })
vim.keymap.set("n", "<C-w>P", function() move_buf_to_tab(-1) end, { desc = "move buffer to previous tab" })
vim.keymap.set({ "n", "t" }, "<C-w>-", "<C-\\><C-n><Cmd>split<CR>", { desc = "split window" })
vim.keymap.set({ "n", "t" }, "<C-w>|", "<C-\\><C-n><Cmd>vsplit<CR>", { desc = "vertical split" })
vim.keymap.set("n", "<C-w><C-j>", "<Cmd>resize -10<CR>",  { desc = "shrink height" })
vim.keymap.set("n", "<C-w><C-k>", "<Cmd>resize +10<CR>",  { desc = "grow height" })
vim.keymap.set("n", "<C-w><C-h>", "<Cmd>vertical resize -10<CR>", { desc = "shrink width" })
vim.keymap.set("n", "<C-w><C-l>", "<Cmd>vertical resize +10<CR>", { desc = "grow width" })
vim.keymap.set("n", "<C-w>=", function() require("markdown_toc").equalize_windows() end,
  { desc = "equalize windows (keep TOC width)" })
vim.keymap.set("n", "<leader>wh", "<Cmd>set wfh<CR>", { desc = "keep window height constant" })
vim.keymap.set("n", "<leader>ww", "<Cmd>set wfw<CR>", { desc = "keep window width constant" })

-- interactive resize mode, same keys as the old ResizeModeStart()
local extras = require("extras")
vim.keymap.set("n", "<C-w>.", function() extras.ResizeModeStart(".", vim.v.count1) end, { desc = "resize mode: grow height" })
vim.keymap.set("n", "<C-w>,", function() extras.ResizeModeStart(",", vim.v.count1) end, { desc = "resize mode: shrink height" })
vim.keymap.set("n", "<C-w>>", function() extras.ResizeModeStart(">", vim.v.count1) end, { desc = "resize mode: grow width" })
vim.keymap.set("n", "<C-w><", function() extras.ResizeModeStart("<", vim.v.count1) end, { desc = "resize mode: shrink width" })

-- --- q: Quickfix ----------------------------------------------------------------
vim.keymap.set("n", "]q", "<Cmd>cn<CR>", { desc = "next quickfix entry" })
vim.keymap.set("n", "[q", "<Cmd>cp<CR>", { desc = "previous quickfix entry" })
vim.keymap.set("n", "<leader>qn", "<Cmd>cn<CR>", { desc = "next quickfix entry" })
vim.keymap.set("n", "<leader>qp", "<Cmd>cp<CR>", { desc = "previous quickfix entry" })
vim.keymap.set("n", "<leader>qo", "<Cmd>copen<CR>", { desc = "open quickfix list" })
vim.keymap.set("n", "<leader>qc", "<Cmd>cclose<CR>", { desc = "close quickfix list" })
vim.keymap.set("n", "<leader>qC", function() vim.fn.setqflist({}) end, { desc = "clear quickfix list" })
vim.keymap.set("n", "<leader>qm", "<Cmd>make<CR>", { desc = "run make" })

-- --- l: Location list ------------------------------------------------------------
vim.keymap.set("n", "]l", "<Cmd>lnext<CR>", { desc = "next location" })
vim.keymap.set("n", "[l", "<Cmd>lprevious<CR>", { desc = "previous location" })
vim.keymap.set("n", "<leader>ln", "<Cmd>lnext<CR>", { desc = "next location" })
vim.keymap.set("n", "<leader>lp", "<Cmd>lprevious<CR>", { desc = "previous location" })
vim.keymap.set("n", "<leader>lo", "<Cmd>lopen<CR>", { desc = "open location list" })
vim.keymap.set("n", "<leader>lc", "<Cmd>lclose<CR>", { desc = "close location list" })
vim.keymap.set("n", "<leader>lC", function() vim.fn.setloclist(0, {}) end, { desc = "clear location list" })

-- --- n: Navigation ----------------------------------------------------------------
vim.keymap.set("n", "<leader>nn", "<Cmd>Lex 30<CR>", { desc = "toggle netrw sidebar [:Lexplore]" })

-- --- t: tables (any table-like structure: markdown, LaTeX tabular, Typst, columns) --
vim.keymap.set("n", "<leader>te", function() require("tableview").open() end,
  { desc = "open table under cursor in sc-im [:TableView]" })
vim.keymap.set("n", "<leader>tE", function() require("tableview").pick() end,
  { desc = "pick table viewer (sc-im/visidata) [:TableViewer]" })

-- --- git (searching; hunk navigation is set up by gitsigns) ------------------------
vim.keymap.set("n", "<leader>gg", [[/^[>=<][>=<][>=<][>=<][>=<][>=<][>=<]<CR>]],
  { desc = "search next merge conflict" })

-- --- misc editing -------------------------------------------------------------------
vim.keymap.set("n", "<leader>bw", function()
  vim.cmd("write !sudo tee -- " .. vim.fn.shellescape(vim.fn.expand("%:p")) .. " >/dev/null")
end, { desc = "write buffer as sudo" })

local function preserve(cmd)
  local view = vim.fn.winsaveview()
  vim.cmd(cmd)
  vim.fn.winrestview(view)
end
vim.keymap.set("n", "<leader>rw", function() preserve([[silent! %s/\s\+$//e]]) end,
  { desc = "strip trailing whitespace from buffer" })
vim.keymap.set("x", "<leader>rw", function() preserve([[silent! '<,'>s/\s\+$//e]]) end,
  { desc = "strip trailing whitespace from selection" })
vim.keymap.set("x", "<leader>ri", function()
  preserve([[silent! '<,'>!awk '{ match($0, /^( *)([^ ].*)$/, arr); l=length(arr[1]); if(l%4==0){ print substr(arr[1], 1, l/2) arr[2] } else { print $0 }}']])
end, { desc = "visually go from 4 to 2 space indent" })
vim.api.nvim_create_user_command("Chmod", function(args)
  -- Accept the old :Chmod '+x' form as well as :Chmod +x; filenames stay literal.
  local mode = args.args:gsub("^['\"](.-)['\"]$", "%1")
  local result = vim.fn.system({ "chmod", mode, "--", vim.fn.expand("%:p") })
  if vim.v.shell_error ~= 0 then vim.notify(result, vim.log.levels.ERROR) end
end, { nargs = 1 })
vim.keymap.set("n", "<leader>rx", "<Cmd>Chmod '+x'<CR>", { desc = "make current file executable" })

-- move lines / chars with Alt+HJKL (replaces vim-move plugin)
vim.keymap.set("n", "<A-J>", "<Cmd>m .+1<CR>==", { desc = "move line down", silent = true })
vim.keymap.set("n", "<A-K>", "<Cmd>m .-2<CR>==", { desc = "move line up", silent = true })
vim.keymap.set("n", "<A-H>", function() extras.move_char(-1) end, { desc = "move char left", silent = true })
vim.keymap.set("n", "<A-L>", function() extras.move_char(1) end,  { desc = "move char right", silent = true })
vim.keymap.set("x", "<A-J>", "<Cmd>m '>+1<CR>gv=gv", { desc = "move selection down", silent = true })
vim.keymap.set("x", "<A-K>", "<Cmd>m '<-2<CR>gv=gv", { desc = "move selection up", silent = true })
vim.keymap.set("x", "<A-H>", "<Cmd>silent '<,'>s/^ //<CR><Cmd>noh<CR>gv", { desc = "move selection left", silent = true })
vim.keymap.set("x", "<A-L>", "<Cmd>silent '<,'>s/^/ /<CR><Cmd>noh<CR>gv", { desc = "move selection right", silent = true })

-- dates and times
vim.keymap.set("n", "<leader>et", "a<C-r>=strftime('%H:%M')<CR><Esc>",  { desc = "print current time" })
vim.keymap.set("n", "<leader>ed", "a<C-r>=strftime('%Y-%m-%d')<CR><Esc>", { desc = "print current date" })
vim.keymap.set("n", "<leader>eD", "a<C-r>=strftime('%Y-%m-%d %H:%M')<CR><Esc>", { desc = "print current datetime" })

-- system clipboard helpers (kept from old config; native clipboard also works)
vim.keymap.set("x", "<leader>ec", "!xclip -f -sel clip<CR>", { desc = "copy selection to system clipboard via xclip" })
vim.keymap.set("n", "<leader>ep", ":-1r !xclip -o -sel clip<CR>", { desc = "paste from system clipboard via xclip" })
vim.keymap.set("i", "<S-D-Insert>", "<C-R>+", { desc = "insert from clipboard (handy voice-to-text)" })
vim.keymap.set("i", "<C-x><C-p>", "<C-x><C-f>", { desc = "path completion" })
vim.keymap.set("i", "<C-w>", "<C-x><C-k>", { desc = "dictionary word completion" })

-- character inspection / misc (g-prefixed, same as before)
vim.keymap.set("n", "gs", "vdp", { desc = "switch current with next character" })
vim.keymap.set("n", "go", function()
  vim.ui.open(vim.fn.expand("<cfile>"))
end, { desc = "open path under cursor in default viewer" })
vim.keymap.set("n", "gA", "<Cmd>ascii<CR>", { desc = "print ascii of character under cursor" })
vim.keymap.set("n", "gm", function()
  for _, id in ipairs(vim.fn.synstack(vim.fn.line("."), vim.fn.col("."))) do
    print(vim.fn.synIDattr(id, "name") .. " -> " .. vim.fn.synIDattr(vim.fn.synIDtrans(id), "name"))
  end
end, { desc = "show highlighting groups under cursor" })
vim.keymap.set("n", "gZ", "<C-]>", { desc = "jump through ctags" })

-- box drawing / editing positions that don't exist yet
vim.keymap.set("x", "<leader>db", ":!ascii2box.pl<CR>", { desc = "convert selection to box drawing diagram" })
vim.keymap.set("n", "<leader>dv", "<Cmd>set virtualedit+=all<CR>", { desc = "allow editing beyond end of line" })

-- combining characters / digraphs (ported from old config)
extras.digraphs()

-- markdown PDF preview (kept from old config). Inside zellij, zathura would
-- open as its own zellij tab/window outside the layout — render the preview
-- in a neovim terminal split (mdcat piped through less) instead.
vim.keymap.set("n", "<leader>sP", function()
  if vim.env.ZELLIJ then
    local file = vim.api.nvim_buf_get_name(0)
    if file == "" then
      vim.notify("sP: current buffer has no file", vim.log.levels.WARN)
      return
    end
    vim.cmd("rightbelow vnew") -- a terminal must not reuse the source buffer
    vim.fn.jobstart({ "sh", "-c", "mdcat --ansi " .. vim.fn.shellescape(file) .. " | less -R" },
      { term = true })
    vim.cmd("startinsert") -- focus the pager and send keys to it immediately
  else
    vim.fn.system({ "zathura", "--fork", "/tmp/nvim-current-md.pdf" })
  end
end, { desc = "preview current markdown (zellij: mdcat split, else zathura)" })

-- started as `nvim notes.md`: also open the TOC sidebar (skipped when the
-- terminal is too small for an 80-column markdown window); the cursor stays
-- in the markdown buffer
if vim.fn.argc() == 1 and vim.fn.argv(0):match("%.md$") then
  local grp = vim.api.nvim_create_augroup("MarkdownTocStartup", { clear = true })
  local id
  id = vim.api.nvim_create_autocmd("FileType", {
    group = grp,
    pattern = "markdown",
    callback = function(args)
      if vim.api.nvim_buf_get_name(args.buf)
          ~= vim.fn.fnamemodify(vim.fn.argv(0), ":p") then
        return -- some other markdown buffer opened first
      end
      vim.api.nvim_del_autocmd(id) -- fire only for the startup file
      vim.schedule(function() require("markdown_toc").open_auto() end)
    end,
  })
end

-- Pons dictionary lookup
vim.keymap.set("n", "<leader>se",
  "<Cmd>execute '!xdg-open \"https://en.pons.com/translate/spanish-german/' . expand('<cword>') . '\"'<CR>",
  { desc = "lookup current word on Pons" })

-- GAMS -----------------------------------------------------------------------
vim.api.nvim_create_autocmd({ "BufNewFile", "BufRead" }, {
  group = group,
  pattern = { "*.gms", "*.lst" },
  callback = function(a)
    if a.match:match("%.gms$") then
      vim.opt_local.filetype = "gams"
      vim.opt_local.foldmethod = "marker"
      vim.opt_local.commentstring = "#%s"
      vim.opt_local.foldmarker = "$onFold,$offFold"
    else
      vim.opt_local.filetype = "gamslst"
      vim.opt_local.buftype = "nowrite"
      vim.opt_local.spell = false
      vim.opt_local.wrap = false
    end
  end,
})
vim.api.nvim_create_autocmd("FileType", {
  group = group,
  pattern = { "gams", "gamslst" },
  callback = function()
    vim.keymap.set("n", "<leader>se", [[/\*\*\*\*\s*\(\$[0-9,]*\s*\)\+\s*$<CR>]],
      { buffer = true, desc = "GAMS search for error" })
    vim.keymap.set("n", "<leader>ss", "<Cmd>edit %:r.lst<CR>", { buffer = true, desc = "edit lst/gms" })
  end,
})
vim.cmd([[command! GamsMakeSetup set efm=%f;%l;%c;%n;%m makeprg=gamserror\ %:r.lst]])
vim.keymap.set("n", "<leader>sg", "<Cmd>GamsMakeSetup<CR>", { desc = "setup make for GAMS" })

-- Matlab ----------------------------------------------------------------------
vim.keymap.set("n", "<leader>rm", function() extras.matlab_run(vim.fn.expand("<cword>")) end,
  { desc = "run word under cursor in Matlab environment" })
vim.api.nvim_create_autocmd("FileType", {
  group = group,
  pattern = "matlab",
  callback = function()
    vim.opt_local.commentstring = "%%%s"
    vim.keymap.set("n", "K", function() extras.matlab_run("help " .. vim.fn.expand("<cword>")) end,
      { buffer = true, desc = "Matlab help for word under cursor" })
  end,
})

-- :Shell – show command output in a new window (kept from old config)
vim.cmd([[command! -complete=shellcmd -nargs=+ Shell call v:lua.require('extras').execute_in_shell(<q-args>)]])

-- terminal buffers -------------------------------------------------------------
vim.api.nvim_create_autocmd("TermOpen", {
  group = group,
  callback = function()
    vim.opt_local.number = false
    vim.opt_local.relativenumber = false
    vim.opt_local.spell = false
    vim.opt_local.cursorline = false
    vim.opt_local.cursorcolumn = false
    vim.opt_local.scrolloff = 0
    -- identity mappings shadow the global clamp mappings so mouse events go
    -- straight through to the terminal app (which may use them itself)
    for _, mode in ipairs({ "n", "x" }) do
      for _, key in ipairs({ "<LeftMouse>", "<LeftDrag>" }) do
        vim.keymap.set(mode, key, key, { buffer = true, remap = true, silent = true })
      end
    end
  end,
})
vim.api.nvim_create_autocmd("BufEnter", { group = group, pattern = "term://*", command = "startinsert" })
vim.keymap.set("t", "<C-g>", "<C-\\><C-n>", { desc = "leave terminal to normal mode" })
vim.keymap.set("t", "<C-e>", function()
  local c = vim.fn.nr2char(vim.fn.getchar())
  return "<C-\\><C-n>\"" .. c .. "pi"
end, { expr = true, desc = "paste register in terminal" })

-- (floating terminals removed — unused; use <leader>bt / <leader>bT for split terminals)

-- fold helper (treesitter folding, replaces old nvim_treesitter#foldexpr)
vim.keymap.set("n", "<leader>bs", function()
  vim.opt_local.foldmethod = "expr"
  vim.opt_local.foldexpr = "v:lua.vim.treesitter.foldexpr()"
end, { desc = "fold based on treesitter" })

-- spell errors into quickfix/location list (via vim-SpellCheck, key-loaded)
vim.keymap.set("n", "<leader>qs", "<Cmd>SpellCheck<CR><Cmd>copen<CR>",   { desc = "quickfix list with spelling errors" })
vim.keymap.set("n", "<leader>ls", "<Cmd>SpellLCheck<CR><Cmd>lopen<CR>", { desc = "location list with spelling errors" })

-- Neovide-only cosmetics
if vim.g.neovide then
  vim.g.neovide_cursor_vfx_mode = "railgun"
end

-- =============================================================================
--  LSP: completely manual. Nothing attaches until you call
--      :LspStart            (picks a server based on the current filetype)
--      :LspStart clangd     (or any server name)
--      :LspStop
--  See lua/lsp.lua
-- =============================================================================
require("lsp").commands()

-- AI Advanced Paste (see lua/aipaste.lua; mappings under <leader>z)
require("aipaste").setup()

-- Math/image preview via the kitty graphics protocol (see lua/mathpreview.lua;
-- mappings under <leader>y, replaces the old standalone/ LaTeX preview)
require("mathpreview").setup()

-- firenvim / neovide laststatus handling is gone; firenvim was removed (see REVIEW.md)
