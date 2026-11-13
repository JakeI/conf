-- Real ImageMagick pixel checks (no model, TeX, GUI or terminal needed).
-- nvim --headless -u NONE -i NONE -n -l tests/frame_pixels.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
assert(vim.fn.executable("convert") == 1, "ImageMagick convert is required")
local M = dofile(root .. "/lua/mathpreview.lua")
local dir = "/tmp/opencode/frame-pixels-" .. vim.uv.os_getpid()
vim.fn.mkdir(dir, "p")
local function run(argv)
  local result = vim.system(argv, { text = false }):wait(15000)
  assert(result.code == 0, tostring(result.stderr))
  return result.stdout or ""
end
local function pixel(bytes, w, x, y)
  return bytes:byte((y * w + x) * 4 + 1, (y * w + x) * 4 + 4)
end
local ok, err = xpcall(function()
  vim.g.mathpreview_padding = 12
  vim.g.mathpreview_border_width = 1
  vim.g.mathpreview_border_radius = 8
  vim.g.mathpreview_border_color = "#7f8c9f"
  vim.g.mathpreview_bg_alpha = 0.4
  local src, framed = dir .. "/source.png", dir .. "/framed.png"
  run({ "convert", "-size", "20x10", "xc:rgb(10,20,30)", src })
  run(M._decorate_argv({ src }, 20, 10, framed))
  local bytes = run({ "convert", framed, "-depth", "8", "rgba:-" })
  assert(#bytes == 46 * 36 * 4, "12px padding and 1px border must produce 46x36")
  local _, _, _, corner_a = pixel(bytes, 46, 0, 0)
  assert(corner_a == 0, "rounded outside corner must be transparent")
  local _, _, _, padding_a = pixel(bytes, 46, 23, 6)
  assert(math.abs(padding_a - 102) <= 1, "padding body must be 40% opaque")
  local _, _, _, border_a = pixel(bytes, 46, 23, 0)
  assert(border_a > padding_a, "border must be more opaque than the body")
  local r, g, b, a = pixel(bytes, 46, 13, 13)
  assert(r == 10 and g == 20 and b == 30 and a == 255,
    "content must start at the exact padding inset, unchanged")
  local _, _, _, before_a = pixel(bytes, 46, 13, 12)
  assert(math.abs(before_a - 102) <= 1, "padding must not contain stretched content")
  vim.g.mathpreview_padding = 0
  vim.g.mathpreview_border_width = 0
  run(M._decorate_argv({ src }, 20, 10, framed))
  bytes = run({ "convert", framed, "-depth", "8", "rgba:-" })
  local _, _, _, clipped_a = pixel(bytes, 20, 0, 0)
  assert(clipped_a == 0, "zero-padding content must also be clipped to rounded corners")
  print("frame_pixels: 7 real pixel/alpha/geometry checks passed")
end, debug.traceback)
vim.fn.delete(dir, "rf")
assert(ok, err)
