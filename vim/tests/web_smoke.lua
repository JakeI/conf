-- real (unmocked) smoke test of the web render path
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local M = dofile(root .. "/lua/mathpreview.lua")
M._cell_override = { 10, 20 }
vim.g.mathpreview_engine = "web"
vim.g.mathpreview_profile = true
assert(M._engine_mode() == "web", "engine mode web")
local ident = M._web_identity()
assert(ident and ident:find("node", 1, true), "web identity resolves node: " .. tostring(ident))

local subject = { kind = "latex", code = "$\\int_0^\\infty e^{-x}\\,dx$" }
local tex, disp = M._web_tex(subject)
assert(tex == "\\int_0^\\infty e^{-x}\\,dx" and disp == false, "inline strip: " .. tex)
tex, disp = M._web_tex({ kind = "latex", code = "\\[\nE=mc^2\n\\]" })
assert(tex == "E=mc^2" and disp == true, "display strip: " .. tex)

local key = M._web_key and nil -- not exposed; exercise via render
-- direct render_web through the internal dispatcher: render() → render_vector
-- direct render_web through the internal dispatcher: render() → render_vector
local seq = M._seq + 1
M._seq = seq
local done = {}
M._render_web(subject, "corner", seq, function(png, w, h, info)

  done[1] = { png = png, w = w, h = h, info = info }
end)
-- png is a data string (b64) or nil; wait for the async chain
vim.wait(10000, function() return done[1] ~= nil end)
local r = done[1] or { png = nil }
assert(r.png, "web render failed: " .. tostring(r.w))
assert(type(r.png) == "string" and #r.png > 100, "png data present")
assert(r.info and r.info.web and r.info.svg and r.info.svg:find("out%.svg$"),
  "web info: " .. vim.inspect(r.info))
-- stage timings: node + rsvg + composite ran
local stages = {}
for _, t in ipairs(M._stage_timings or {}) do stages[t.stage] = t end
assert(stages["web-render"], "node stage timed")
assert(stages["rsvg"], "rsvg stage timed")
assert(stages["composite"], "composite stage timed")
print(("web smoke OK: %d bytes, w=%s h=%s, node=%.0fms rsvg=%.0fms comp=%.0fms")
  :format(#r.png, tostring(r.w), tostring(r.h),
    (stages["web-render"].end_ns - stages["web-render"].start_ns) / 1e6,
    (stages["rsvg"].end_ns - stages["rsvg"].start_ns) / 1e6,
    (stages["composite"].end_ns - stages["composite"].start_ns) / 1e6))
-- cached rerender: node must NOT run again
done = {}
M._seq = seq + 1
M._stage_timings = {}
M._render_web(subject, "corner", M._seq, function(png, w, h, info)
  done[1] = { png = png, w = w, h = h, info = info }
end)
vim.wait(10000, function() return done[1] ~= nil end)
local r2 = done[1]
assert(r2 and r2.png, "cached rerender failed: " .. tostring(r2 and r2.w))
local stages2 = {}
for _, t in ipairs(M._stage_timings or {}) do stages2[t.stage] = t end
assert(not stages2["web-render"], "node must not rerun on cached svg")
assert(stages2["rsvg"] and stages2["composite"], "rsvg + composite on cached svg")
print("cached rerender OK (no node stage)")
