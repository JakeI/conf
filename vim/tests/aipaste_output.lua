-- Advanced Paste transport/output robustness tests.
-- Run from vim/: nvim --headless -u NONE -i NONE -n -l tests/aipaste_output.lua
--
-- Uses a fake vim.system (no live backend). Against the pre-transport baseline
-- module these tests are red: it had no _parse_events/_extract_result and
-- concatenated every text event (see tests/fixtures/aipaste/leaky_stream.jsonl).
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
local paste = require("aipaste")

local real_nonce, real_session = paste._nonce, paste._current_session
local passed, failed = 0, {}
local function check(name, cond, extra)
  if cond then
    passed = passed + 1
  else
    failed[#failed + 1] = name .. (extra and (" | " .. tostring(extra)) or "")
  end
end

local function ev(typ, part)
  return vim.json.encode({ type = typ, timestamp = 1, sessionID = "s", part = part })
end
local function text_ev(id, msg, body)
  return ev("text", { id = id, sessionID = "s", messageID = msg, type = "text",
    text = body, time = { start = 1, ["end"] = 2 } })
end
local function step(kind, id, msg, reason)
  return ev(kind, { id = id, sessionID = "s", messageID = msg,
    type = kind == "step_start" and "step-start" or "step-finish",
    reason = reason })
end

local N = "nonce-123"
paste._nonce = function() return N end
vim.g.aipaste_use_session = false

-- -- event-level parsing ------------------------------------------------------
local steps, why = paste._parse_events(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "interim plan: I am thinking about hyphens"),
  ev("tool_use", { partID = "p2", type = "tool", tool = "read", state = {} }),
  step("step_finish", "p3", "m1", "tool-calls"),
  ev("reasoning", { id = "p4", type = "reasoning", text = "hidden thoughts" }),
  step("step_start", "p5", "m2"),
  text_ev("t2", "m2", '{"nonce":"' .. N .. '","text":"RESULT"}'),
  step("step_finish", "p6", "m2", "stop"),
}, "\n"))
check("parse: stream with interim/reasoning/tool parses", type(steps) == "table", why)
check("parse: two steps", #steps == 2, tostring(steps and #steps))
check("parse: final step holds the deliverable text",
  steps and steps[2][1].text == '{"nonce":"' .. N .. '","text":"RESULT"}')

local result = paste._extract_result(steps[2][1].text, N)
check("extract: envelope taken", result == "RESULT", tostring(result))

-- streaming update of one text part: the last version wins, no duplication
local dup = paste._parse_events(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "part"),
  text_ev("t1", "m1", "part two"),
  step("step_finish", "p2", "m1", "stop"),
}, "\n"))
check("streaming: same part id keeps the latest text",
  dup[1][1].text == "part two" and #dup[1] == 1)

-- -- leaky_stream.jsonl fixture (mimics the user's deliberative prose leak) ----
local fixture = table.concat(vim.fn.readfile(
  root .. "/tests/fixtures/aipaste/leaky_stream.jsonl"), "\n"):gsub("__NONCE__", N)
local fsteps, fwhy = paste._parse_events(fixture)
check("fixture: parses", type(fsteps) == "table", fwhy)
local ftexts = {}
for _, p in ipairs(fsteps and fsteps[#fsteps] or {}) do
  ftexts[#ftexts + 1] = p.text
end
local fresult = paste._extract_result(table.concat(ftexts, "\n"), N)
check("fixture: only the final deliverable survives the leaky stream",
  fresult == "The quick brown fox jumps over the lazy dog — café ∇ ≤ 🚀",
  tostring(fresult))
check("fixture: interim chatter is gone",
  not (fresult or ""):find("user wants x", 1, true)
    and not (fresult or ""):find("thinking", 1, true))

-- -- old-baseline failure reproduced: naive concatenation of all text events ----
local concatenated = {}
for line in (fixture .. "\n"):gmatch("([^\n]*)\n") do
  local ok, e = pcall(vim.json.decode, line)
  if ok and e.type == "text" and e.part and e.part.text then
    concatenated[#concatenated + 1] = e.part.text
  end
end
check("baseline: naive concatenation WOULD leak deliberative prose",
  table.concat(concatenated, "\n"):find("user wants x", 1, true) ~= nil)

-- -- prose that discusses "thinking" is preserved ------------------------------
check("preserve: deliverable may discuss thinking",
  paste._extract_result(
    '{"nonce":"' .. N .. '","text":"I was thinking about the wording"}', N)
    == "I was thinking about the wording")

-- -- envelope tolerance --------------------------------------------------------
check("tolerate: prose before the envelope (observed live)",
  paste._extract_result('Let me answer.\n{"nonce":"' .. N
    .. '","text":"A"}', N) == "A")
check("tolerate: outer markdown fence",
  paste._extract_result('```json\n{"nonce":"' .. N .. '","text":"B"}\n```', N) == "B")
check("tolerate: trailing whitespace after the object",
  paste._extract_result('{"nonce":"' .. N .. '","text":"C"}\n\n  ', N) == "C")

-- -- exact preservation inside the envelope ------------------------------------
local fancy = "```\nindented\n  line\ttab — üñí ∇ ≤ 🚀\n```"
check("preserve: unicode/emoji/fences/indentation/newlines exact",
  paste._extract_result(vim.json.encode({ nonce = N, text = fancy }), N) == fancy)
check("preserve: trailing newline inside the envelope kept",
  paste._extract_result('{"nonce":"' .. N .. '","text":"line\\n"}', N) == "line\n")

-- -- rejection paths (never a raw-text fallback) -------------------------------
local function reject(txt, tag)
  check("reject: " .. tag, paste._extract_result(txt, N) == nil, tostring(txt))
end
reject('{"nonce":"other-' .. N .. '","text":"stale"}', "wrong nonce (stale result)")
reject('{"nonce":"' .. N .. '"}', "missing text field")
reject('{"nonce":"' .. N .. '","text":""}', "empty text")
reject('{"nonce":"' .. N .. '","text":42}', "non-string text")
reject('just prose about the rewrite, no envelope', "bare prose")
reject('{"nonce":"' .. N .. '","text":"cut', "malformed json")
check("reject: empty stdout has no steps",
  paste._parse_events("") == nil and select(2, paste._parse_events("")) == "no text events")
check("reject: non-json noise alone yields no steps",
  select(1, paste._parse_events("warning: something\n")) == nil)

-- -- error events (opencode run exits 0 on them) --------------------------------
local esteps, ewhy = paste._parse_events(
  '{"type":"error","timestamp":1,"sessionID":"s",'
  .. '"error":{"type":"unknown","message":"Agent not found: \\"x\\""}}')
check("error event: reported", esteps == nil and ewhy:find("Agent not found") ~= nil,
  tostring(ewhy))

-- -- run-level wiring with a fake vim.system -----------------------------------
local real_system = vim.system
local call
local function fake_run(argv, opts, cb)
  call = { argv = argv, opts = opts, cb = cb }
  return { wait = function() end, stop = function() end, pid = -1 }
end
local function spawn(item, sel)
  call = nil
  vim.system = fake_run
  paste.run(item, "the text", sel)
  vim.system = real_system
  assert(call, "run did not spawn a process")
  return call
end
local function deliver(res)
  call.cb(res)
  vim.wait(100) -- flush the vim.schedule callback
end
local function run(item, sel, res)
  local c = spawn(item, sel)
  deliver(res)
  return c
end
local function make_sel(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  vim.bo[buf].filetype = ""
  return { buf = buf, srow = 1, scol = 0, erow = #lines,
    ecol = #(lines[#lines] or ""),
    snapshot = vim.api.nvim_buf_get_lines(buf, 0, #lines, true) }
end
local function buf_lines(sel)
  return vim.api.nvim_buf_get_lines(sel.buf, 0, -1, true)
end
local function raw_res(stdout)
  return { code = 0, stdout = stdout, stderr = "" }
end
local function ok_res(envelope_text)
  -- stdout is the event stream; the envelope arrives inside a text event
  return raw_res(table.concat({
    step("step_start", "p1", "m1"),
    text_ev("t1", "m1", envelope_text),
    step("step_finish", "p2", "m1", "stop"),
  }, "\n"))
end
local ITEM = { name = "test action", desc = "", key = "", output = "replace",
  prompt = "Fix this: {text}" }

-- replacement, argv contract
vim.g.aipaste_model = nil
local sel = make_sel({ "old line" })
run(ITEM, sel, ok_res('{"nonce":"' .. N .. '","text":"new line"}'))
check("run: buffer replaced with the envelope text",
  table.concat(buf_lines(sel), "\n") == "new line",
  table.concat(buf_lines(sel), "\n"))
check("run: default model unchanged (kit/alias.medium-local)",
  vim.list_contains(call.argv, "kit/alias.medium-local"), table.concat(call.argv, " "))
check("run: --format json present",
  vim.list_contains(call.argv, "--format") and vim.list_contains(call.argv, "json"))
check("run: --archived in standalone mode", vim.list_contains(call.argv, "--archived"))
check("run: no --thinking flag", not vim.list_contains(call.argv, "--thinking"))
check("run: prompt ends with the nonce-scoped output contract",
  call.argv[#call.argv]:find('{"nonce":"' .. N .. '","text":"', 1, true) ~= nil
    and call.argv[#call.argv]:find("OUTPUT CONTRACT", 1, true) ~= nil)
check("run: user text substituted before the contract",
  call.argv[#call.argv]:find("Fix this: the text", 1, true) ~= nil)

-- explicit model override preserved
vim.g.aipaste_model = "other/model-x"
sel = make_sel({ "old" })
run(ITEM, sel, ok_res('{"nonce":"' .. N .. '","text":"x"}'))
check("run: explicit model override preserved",
  vim.list_contains(call.argv, "other/model-x"))
vim.g.aipaste_model = nil

-- session mode flags
paste._current_session = function() return "ses_test" end
vim.g.aipaste_use_session = true
sel = make_sel({ "old" })
run(ITEM, sel, ok_res('{"nonce":"' .. N .. '","text":"x"}'))
check("run: -s <session> in session mode",
  vim.list_contains(call.argv, "-s") and vim.list_contains(call.argv, "ses_test"))
check("run: no --archived in session mode", not vim.list_contains(call.argv, "--archived"))
vim.g.aipaste_use_session = false
paste._current_session = real_session

-- -- terminal-step gate (regression: unfinished/truncated streams) -------------
local function last_flags(stream)
  local s = paste._parse_events(stream)
  return s and s[#s].finished, s and s[#s].reason, s
end
local fin, reason, s = last_flags(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "x"),
  step("step_finish", "p2", "m1", "stop"),
}, "\n"))
check("gate: stop marks the final step finished", fin == true and reason == "stop")
local fin2, reason2 = last_flags(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "plan chatter"),
  step("step_finish", "p2", "m1", "tool-calls"),
}, "\n"))
check("gate: tool-calls is recorded, not terminal",
  fin2 == true and reason2 == "tool-calls")
local fin3, reason3 = last_flags(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", '{"nonce":"' .. N .. '","text":"cut off"}'),
}, "\n")) -- no step_finish at all (truncated stream)
check("gate: missing step_finish leaves the step unfinished",
  fin3 == false and reason3 == nil)
local fin4 = last_flags(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "a"),
  step("step_finish", "p2", "m1", "stop"),
  text_ev("t2", "m2", "b"), -- torn stream: text after the final finish
}, "\n"))
check("gate: text after the final finish opens an unfinished step", fin4 == false)

-- -- failure paths leave the buffer unchanged ----------------------------------
local notifs = {}
local real_notify = vim.notify
vim.notify = function(msg) notifs[#notifs + 1] = msg end
local function notified(pattern)
  for _, m in ipairs(notifs) do
    if m:find(pattern, 1, true) then
      return true
    end
  end
  return false
end

local function unchanged(tag, res, item)
  notifs = {}
  local s = make_sel({ "untouched" })
  run(item or ITEM, s, res)
  check("unchanged: " .. tag, table.concat(buf_lines(s), "\n") == "untouched",
    table.concat(buf_lines(s), "\n"))
  check("notified: " .. tag, #notifs > 0)
end
unchanged("nonzero exit", { code = 1, stdout = "", stderr = "boom" })
unchanged("timeout kill", { code = 124, stdout = "", stderr = "" })
notifs = {}
run(ITEM, make_sel({ "untouched" }), { code = 124, stdout = "", stderr = "" })
check("timeout message mentions the kill", notified("timeout"), table.concat(notifs, " / "))
unchanged("empty stdout", ok_res(""))
unchanged("only chatter, no envelope", raw_res(table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "I am thinking the text is fine as is."),
  step("step_finish", "p2", "m1", "stop"),
}, "\n")))
unchanged("wrong nonce", ok_res('{"nonce":"stale","text":"nope"}'))
unchanged("error event with exit 0", raw_res(
  '{"type":"error","timestamp":1,"sessionID":"s",'
  .. '"error":{"type":"unknown","message":"Agent not found"}}'))

-- terminal-step gate at run level (regressions for unfinished/truncated runs)
local envelope = '{"nonce":"' .. N .. '","text":"must not land"}'
local function run_rejected(tag, stdout)
  notifs = {}
  local s2 = make_sel({ "untouched" })
  run(ITEM, s2, raw_res(stdout))
  check("unchanged: " .. tag, table.concat(buf_lines(s2), "\n") == "untouched",
    table.concat(buf_lines(s2), "\n"))
  check("notified: " .. tag, notified("nothing was changed"), table.concat(notifs, " / "))
end
run_rejected("final step ended tool-calls (cut-off run)", table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", envelope),
  step("step_finish", "p2", "m1", "tool-calls"),
}, "\n"))
run_rejected("truncated stream without step_finish", table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", envelope),
}, "\n"))
run_rejected("length-limited final step", table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", envelope),
  step("step_finish", "p2", "m1", "length"),
}, "\n"))
run_rejected("unknown terminal reason", table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", envelope),
  step("step_finish", "p2", "m1", "mystery"),
}, "\n"))
run_rejected("torn stream: text after the final finish", table.concat({
  step("step_start", "p1", "m1"),
  text_ev("t1", "m1", "ok"),
  step("step_finish", "p2", "m1", "stop"),
  text_ev("t2", "m2", envelope),
}, "\n"))
notifs = {}
do
  local s2 = make_sel({ "old" })
  run(ITEM, s2, raw_res(table.concat({
    step("step_start", "p1", "m1"),
    text_ev("t1", "m1", "plan chatter"),
    step("step_finish", "p2", "m1", "tool-calls"),
    step("step_start", "p3", "m2"),
    text_ev("t3", "m2", envelope),
    step("step_finish", "p4", "m2", "stop"),
  }, "\n")))
  check("gate: tool-calls step before a stop-final step is accepted",
    table.concat(buf_lines(s2), "\n") == "must not land",
    table.concat(buf_lines(s2), "\n"))
end

-- -- selection changed / buffer closed fallbacks --------------------------------
notifs = {}
do
  local s = make_sel({ "first", "second" })
  s.erow, s.ecol = 1, #("first") -- the selection covers line 1 only
  vim.api.nvim_buf_set_lines(s.buf, 0, 0, true, { "inserted before" }) -- changed!
  local wins = #vim.api.nvim_list_wins()
  run(ITEM, s, ok_res('{"nonce":"' .. N .. '","text":"x"}'))
  check("fallback: selection changed -> popup, buffer not modified",
    table.concat(buf_lines(s), "\n") == "inserted before\nfirst\nsecond"
      and #vim.api.nvim_list_wins() == wins + 1,
    table.concat(buf_lines(s), "\n"))
  check("fallback: selection change notified", notified("selection changed"))
end
notifs = {}
do
  local s = make_sel({ "gone" })
  vim.api.nvim_buf_delete(s.buf, { force = true })
  local wins = #vim.api.nvim_list_wins()
  run(ITEM, s, ok_res('{"nonce":"' .. N .. '","text":"x"}'))
  check("fallback: buffer closed -> popup", #vim.api.nvim_list_wins() == wins + 1)
  check("fallback: buffer closure notified", notified("buffer was closed"))
end
vim.notify = real_notify

-- -- system field -> real system instruction via scoped agent ------------------
local persona = "You are a meticulous professional proofreader and senior copy editor"
  .. " with decades of experience correcting texts in every language and register."
  .. " You never miss an error of any kind."
local action = paste._find_action("Correct Grammar and spelling")
check("yaml: proofreading action exists", action ~= nil)
check("yaml: key g / output replace",
  action and action.key == "g" and action.output == "replace")
check("yaml: system parsed non-null and exact",
  action and action.system == persona, tostring(action and action.system))

local sys_item = { name = "with system", desc = "", key = "", output = "replace",
  system = persona, prompt = "Correct: {text}" }
sel = make_sel({ "Teh cat" })
local sys_call = spawn(sys_item, sel)
local agent_idx
for i, a in ipairs(sys_call.argv) do
  if a == "--agent" then
    agent_idx = i
  end
end
check("agent: --agent flag with scoped id",
  agent_idx ~= nil and sys_call.argv[agent_idx + 1]:find("^aipaste%-") ~= nil,
  table.concat(sys_call.argv, " ", 1, (agent_idx or 1) + 1))
local cfg_path = sys_call.opts.cwd
  and vim.fs.joinpath(sys_call.opts.cwd, "opencode.json")
check("agent: run cwd is the temporary project dir", cfg_path ~= nil)
check("agent: env PWD aligned with the cwd (opencode reads $PWD)",
  sys_call.opts.env.PATH ~= nil and sys_call.opts.env.PWD == sys_call.opts.cwd)
check("agent: temp config exists before the run finishes", vim.fn.getftime(cfg_path) > 0)
local okj, cfg = pcall(vim.json.decode, table.concat(vim.fn.readfile(cfg_path), "\n"))
check("agent: config is valid json", okj, tostring(cfg))
local agent = okj and cfg.agents[sys_call.argv[agent_idx + 1]]
check("agent: persona is the real system field (not a prompt prefix)",
  agent and agent.system == persona, tostring(agent and agent.system))
check("agent: mode primary / deny-all permissions, not hidden",
  agent and agent.mode == "primary" and agent.hidden == nil
    and vim.deep_equal(agent.permissions,
      { { action = "*", resource = "*", effect = "deny" } }))
deliver(ok_res('{"nonce":"' .. N .. '","text":"The cat"}'))
check("agent: result applied to the buffer",
  table.concat(buf_lines(sel), "\n") == "The cat", table.concat(buf_lines(sel), "\n"))
check("agent: temp config removed after the run", vim.fn.getftime(cfg_path) == -1)

-- non-system actions keep the default agent
sel = make_sel({ "old" })
run(ITEM, sel, ok_res('{"nonce":"' .. N .. '","text":"x"}'))
check("no system: no --agent, no cwd/env override",
  not vim.list_contains(call.argv, "--agent") and call.opts.cwd == nil
    and call.opts.env == nil)

-- session mode + system persona: refused without spawning (no silent
-- standalone switch, no mutation of the running session)
do
  local cap = {}
  local rn = vim.notify
  vim.notify = function(m) cap[#cap + 1] = m end
  paste._current_session = function() return "ses_user_running" end
  vim.g.aipaste_use_session = true
  local s4 = make_sel({ "old" })
  call = nil
  local ok_refuse = pcall(paste.run, sys_item, "the text", s4)
  vim.g.aipaste_use_session = false
  paste._current_session = real_session
  vim.notify = rn
  local refuse_note = false
  for _, m in ipairs(cap) do
    if m:find("session mode", 1, true) and m:find("nothing was changed", 1, true) then
      refuse_note = true
    end
  end
  check("session+system: refused without spawning a run",
    ok_refuse == true and call == nil)
  check("session+system: explicit failure notification", refuse_note,
    table.concat(cap, " / "))
  check("session+system: buffer unchanged", table.concat(buf_lines(s4), "\n") == "old")
  check("session+system: no --agent/--archived argv built", call == nil)
end

-- scoped_agent test hook directly
local hook_agent = paste._scoped_agent("persona X", "nonce-x")
local hook_cfg = vim.json.decode(table.concat(vim.fn.readfile(hook_agent.path), "\n"))
check("agent hook: id/content/cleanup",
  hook_cfg.agents["aipaste-nonce-x"].system == "persona X"
    and vim.fn.delete(hook_agent.dir, "rf") == 0)

-- default nonce: unique without mutating the global RNG (uses uv.random)
do
  local seen = {}
  for _ = 1, 50 do
    seen[#seen + 1] = real_nonce()
  end
  local uniq = {}
  for _, x in ipairs(seen) do
    uniq[x] = true
  end
  check("nonce: 50 default nonces all unique", #vim.tbl_keys(uniq) == 50)
  check("nonce: hex-dash format (valid opencode agent id)",
    seen[1]:match("^%x+%-%x+$") ~= nil, seen[1])
end

-- spawn throw: fail-safe notification, buffer unchanged, temp config removed
do
  local cap = {}
  local rn = vim.notify
  vim.notify = function(m) cap[#cap + 1] = m end
  local s3 = make_sel({ "old" })
  local seen
  vim.system = function(argv, opts)
    seen = opts
    error("spawn boom")
  end
  pcall(paste.run, sys_item, "the text", s3)
  vim.system = real_system
  vim.notify = rn
  local found = false
  for _, m in ipairs(cap) do
    if m:find("cannot run opencode", 1, true) then
      found = true
    end
  end
  check("spawn throw: fail-safe notification", found, table.concat(cap, " / "))
  check("spawn throw: buffer unchanged", table.concat(buf_lines(s3), "\n") == "old")
  check("spawn throw: temp config dir removed",
    seen ~= nil and seen.cwd ~= nil and vim.fn.isdirectory(seen.cwd) == 0)
end

-- restore
paste._nonce = real_nonce
paste._current_session = real_session
vim.g.aipaste_use_session = nil

print(("aipaste_output: %d checks passed, %d failed"):format(passed, #failed))
for _, f in ipairs(failed) do
  print("FAIL: " .. f)
end
os.exit(#failed == 0 and 0 or 1)
