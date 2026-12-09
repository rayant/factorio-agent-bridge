-- agent-bridge: RCON command "/ab <json>" for external agents.
-- Request:  {"id": "...", "op": "...", "args": {...}}
-- Response: {"id": "...", "ok": true, "tick": N, "result": ...}
--        or {"id": "...", "ok": false, "tick": N, "err": {"code": "...", "msg": "..."}}
-- Every handler runs inside pcall. No create_entity, no item spawning, no teleport;
-- items move only through the audited helper scripts/ab_transfer.lua (conserved).
local st = require("scripts.ab_state")
local jobs = require("scripts.ab_jobs")
local OPS = require("scripts.ab_ops")
local watch = require("scripts.ab_watch")
local ac = require("scripts.ab_anticheat")
local ui = require("scripts.ab_ui")
local U = require("scripts.ab_util")

local function reply(cmd, out)
  local json = helpers.table_to_json(out)
  if cmd.player_index then
    local p = game.get_player(cmd.player_index)
    if p then p.print(json) end
  else
    rcon.print(json)
  end
end

local function handle(cmd)
  if not storage.ab then st.init() end
  local s = st.get()
  s.cmd_count = s.cmd_count + 1
  s.last_cmd_tick = game.tick
  local req_id
  local ok, res = pcall(function()
    local param = cmd.parameter
    if param == nil or param == "" then
      error({ab_err = true, code = "BAD_REQUEST", msg = "usage: /ab {\"id\":..,\"op\":..,\"args\":{..}}"}, 0)
    end
    local req = helpers.json_to_table(param)
    if type(req) ~= "table" then
      error({ab_err = true, code = "BAD_JSON", msg = "parameter is not a JSON object"}, 0)
    end
    req_id = req.id
    local handler = OPS[req.op or ""]
    if not handler then
      error({ab_err = true, code = "UNKNOWN_OP", msg = "unknown op: " .. tostring(req.op)}, 0)
    end
    local args = req.args
    if type(args) ~= "table" then args = {} end
    return handler(args, cmd)
  end)
  local out = {id = req_id, ok = ok, tick = game.tick}
  if ok then
    out.result = res
  elseif type(res) == "table" and res.ab_err then
    out.err = {code = res.code, msg = res.msg}
  else
    out.err = {code = "LUA_ERROR", msg = tostring(res)}
  end
  local sok, serr = pcall(reply, cmd, out)
  if not sok then
    pcall(reply, cmd, {id = req_id, ok = false, tick = game.tick,
                       err = {code = "ENCODE_ERROR", msg = tostring(serr)}})
  end
end

commands.add_command("ab", "Мост агентов: /ab <JSON-запрос>", handle)

script.on_init(function() st.init(); ac.init(); pcall(ac.scan) end)
script.on_configuration_changed(function() st.init(); ac.init(); pcall(ac.scan) end)

script.on_event(defines.events.on_tick, function(event)
  local s = storage.ab
  if not s then return end
  s.on_tick_count = s.on_tick_count + 1
  s.last_on_tick = event.tick
  local ok, err = pcall(jobs.on_tick, event.tick)
  if not ok then st.push_event("error", {where = "on_tick", msg = tostring(err)}) end
  local aok, aerr = pcall(ac.on_tick, event.tick)
  if not aok then st.push_event("error", {where = "anticheat", msg = tostring(aerr)}) end
end)

-- 0.8.3: the "Агенты" panel under the minimap, refreshed once a second
script.on_nth_tick(60, function()
  if not storage.ab then return end
  local ok, err = pcall(ui.on_second)
  if not ok then st.push_event("error", {where = "ui", msg = tostring(err)}) end
end)

script.on_event(defines.events.on_player_mined_item, function(event)
  if storage.ab then pcall(jobs.on_player_mined_item, event) end
end)

script.on_event(defines.events.on_player_crafted_item, function(event)
  if storage.ab then pcall(jobs.on_player_crafted_item, event) end
end)

-- Answer to LuaSurface.request_path (act.walk); may arrive several ticks after the request.
script.on_event(defines.events.on_script_path_request_finished, function(event)
  if not storage.ab then return end
  local ok, err = pcall(jobs.on_path_finished, event)
  if not ok then st.push_event("error", {where = "on_script_path_request_finished", msg = tostring(err)}) end
end)

script.on_event(defines.events.on_research_finished, function(event)
  if storage.ab and event.research and event.research.valid then
    st.push_event("research.finished", {name = event.research.name})
  end
end)

script.on_event(defines.events.on_player_died, function(event)
  if storage.ab then pcall(watch.on_player_died, event) end
end)

script.on_event(defines.events.on_entity_died, function(event)
  if storage.ab then pcall(watch.on_entity_died, event) end
end)

-- Throttled per player inside the handler; the filter keeps it to characters only.
script.on_event(defines.events.on_entity_damaged, function(event)
  if storage.ab then pcall(watch.on_character_damaged, event) end
end, {{filter = "type", type = "character"}})

-- Anti-cheat (0.8.0): observers only, see scripts/ab_anticheat.lua.
local function guarded(fn)
  return function(event)
    if not storage.ab then return end
    local ok, err = pcall(fn, event)
    if not ok then st.push_event("error", {where = "anticheat", msg = tostring(err)}) end
  end
end

-- 0.9.1: remember a leaving player's character so agents can keep playing it (see ab_util.offline_character)
script.on_event(defines.events.on_pre_player_left_game, function(event)
  pcall(U.remember_leaving, game.get_player(event.player_index))
end)
script.on_event(defines.events.on_player_joined_game, function(event)
  pcall(U.forget_leaving, game.get_player(event.player_index))
end)
script.on_event(defines.events.on_console_command, guarded(ac.on_console_command))
script.on_event(defines.events.on_player_toggled_map_editor, guarded(ac.on_player_state_event))
script.on_event(defines.events.on_player_controller_changed, guarded(ac.on_player_state_event))
script.on_event(defines.events.on_player_cheat_mode_enabled, guarded(ac.on_player_state_event))
script.on_event(defines.events.on_runtime_mod_setting_changed, guarded(ac.on_setting_changed))
