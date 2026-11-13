-- OPT IN: AIPASTE_LIVE=1 nvim --headless -u NONE -i NONE -n -l tests/proofreading_live.lua
-- Sends only the first two synthetic fixtures to the user's configured default
-- model. This evaluates a small sample, not general proofreading correctness.
assert(vim.env.AIPASTE_LIVE == "1", "live model test requires AIPASTE_LIVE=1")
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
vim.g.aipaste_use_session = false
vim.g.aipaste_timeout = 90
local errors = {}
vim.notify = function(msg, level)
  if level == vim.log.levels.ERROR then errors[#errors + 1] = tostring(msg) end
end
require("aipaste").setup()
local cases = vim.json.decode(table.concat(
  vim.fn.readfile(root .. "/tests/fixtures/proofreading_cases.json"), "\n"))
local observations, failures = {}, 0
local function text()
  return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, true), "\n")
end
for i = 1, 2 do
  local case = cases[i]
  errors = {}
  vim.api.nvim_buf_set_lines(0, 0, -1, true, vim.split(case.input, "\n", {plain=true}))
  vim.bo.filetype = "markdown"
  local ok, err = pcall(vim.cmd, "%AIPaste Correct Grammar and spelling")
  if not ok then errors[#errors + 1] = tostring(err) end
  local completed = vim.wait(92000, function()
    return text() ~= case.input or #errors > 0
  end, 20)
  local got = text()
  local passed = completed and #errors == 0 and got == case.expected
  if not passed then failures = failures + 1 end
  observations[#observations + 1] = {
    name = case.name, passed = passed, expected = case.expected,
    actual = got, errors = errors, completed = completed,
  }
  print((passed and "PASS " or "FAIL ") .. case.name)
end
if vim.env.AIPASTE_LIVE_REPORT then
  vim.fn.writefile({vim.json.encode(observations)}, vim.env.AIPASTE_LIVE_REPORT)
end
assert(failures == 0, vim.json.encode(observations))
print("proofreading_live: 2 synthetic cases passed using the unchanged default model")
