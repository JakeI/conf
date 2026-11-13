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
print("startup: all Lua modules parse; Advanced Paste setup and operator mapping pass")
