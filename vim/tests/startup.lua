-- Run from vim/: nvim --headless -u NONE -i NONE -n -l tests/startup.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local failures = {}
for _, path in ipairs(vim.fn.glob(root .. "/lua/**/*.lua", false, true)) do
  local chunk, err = loadfile(path)
  if not chunk then failures[#failures + 1] = err end
end
local chunk, err = loadfile(root .. "/init.lua")
if not chunk then failures[#failures + 1] = err end
assert(#failures == 0, table.concat(failures, "\n"))
vim.opt.runtimepath:prepend(root)
local paste = require("aipaste")
paste.setup()
assert(vim.fn.exists(":AIPaste") == 2, "AIPaste command was not installed")
assert(vim.fn.maparg("<leader>zf", "n") ~= "", "operator mapping missing")
assert(vim.fn.maparg("<leader>zg", "n") ~= "", "proofreading operator missing")
assert(vim.fn.maparg("<leader>zg", "x") ~= "", "proofreading selection mapping missing")
assert(vim.tbl_contains(paste.complete_actions("Correct"), "Correct Grammar and spelling"),
  "proofreading action missing from actual Lua prompt parser")
print("startup: all Lua modules parse; Advanced Paste setup and operator mapping pass")
