" Svelte components. Treesitter's svelte parser handles highlighting once the
" FileType event fires (lua/plugins.lua starts treesitter for every filetype).
autocmd BufNewFile,BufRead *.svelte set filetype=svelte
