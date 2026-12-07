-- Anti-cheat (mod 0.8.0): detect cheat commands / editor / god / cheat mode, neutralise what
-- can be neutralised, and keep a permanent integrity record in storage.ab.integrity.
-- A mod cannot cancel an engine command before it runs (on_console_command is an observer):
-- Lua commands are only DETECTED; editor, god controller and cheat_mode are also REVERTED
-- in mode "block". The record never clears by itself.
local st = require("scripts.ab_state")

local M = {}

M.SETTING = "agent-bridge-anticheat-mode"
local SCAN_EVERY = 60          -- ticks between state scans (also run on every integrity.get / events.poll)
local INCIDENT_CAP = 200       -- incidents kept in the record (count keeps growing)
local PARAM_MAX = 200

-- Console command names (without the slash) that run Lua or switch to a cheat environment.
local LUA_CMDS = {
  ["c"] = true, ["command"] = true, ["sc"] = true, ["silent-command"] = true,
  ["mc"] = true, ["measured-command"] = true,
}
local CHEAT_CMDS = {["editor"] = "editor", ["cheat"] = "cheat"}

local function rec()
  local s = st.get()
  s.integrity = s.integrity or {
    tainted = false, first_taint_tick = nil, count = 0, incidents = {},
    active = {},        -- "<player_index>:<kind>" -> true while the state is still observed
    last_char = {},     -- player_index -> last LuaEntity character seen under the character controller
    console_used_seen = false, lua_seen = false,
  }
  return s.integrity
end

function M.init() rec() end

function M.mode()
  local ok, v = pcall(function() return settings.global[M.SETTING].value end)
  if ok and v == "record" then return "record" end
  return "block"
end

local function trunc(s)
  s = tostring(s or "")
  if #s > PARAM_MAX then return s:sub(1, PARAM_MAX) .. "..." end
  return s
end

local function say(msg)
  pcall(function() game.print(msg, {color = {r = 1, g = 0.25, b = 0.25}}) end)
end

-- Append an incident, set the taint, push the critical event and tell everyone (Russian).
local function record(p_index, p_name, kind, command, params, extra)
  local r = rec()
  local now = game.tick
  if not r.tainted then r.tainted = true; r.first_taint_tick = now end
  r.count = r.count + 1
  local inc = {tick = now, player = p_name, player_index = p_index, kind = kind,
               command = command, parameters = params and trunc(params) or nil}
  if extra then for k, v in pairs(extra) do inc[k] = v end end
  r.incidents[#r.incidents + 1] = inc
  if #r.incidents > INCIDENT_CAP then table.remove(r.incidents, 1) end
  local text
  if command then
    text = "Чит-команда: " .. p_name .. " /" .. command .. ((params and params ~= "") and (" " .. trunc(params)) or "")
  else
    text = "Чит: " .. p_name .. " — " .. kind
  end
  st.push_event("integrity.cheat", {severity = "critical", msg = text, player = p_name, player_index = p_index,
                                    kind = kind, command = command, parameters = inc.parameters,
                                    mode = M.mode(), count = r.count})
  say("[АНТИЧИТ] " .. text .. " — забег помечен как нечестный (режим: " .. M.mode() .. ")")
  return inc
end

-- Put a player back under their character. Returns true / false, reason.
local function return_to_character(p)
  local r = rec()
  local ch = r.last_char[p.index]
  if not (ch and ch.valid) then
    local ok, c = pcall(function() return p.character end)
    ch = ok and c or nil
  end
  if not (ch and ch.valid) then
    local ok, list = pcall(function() return p.get_associated_characters() end)
    if ok and list then
      for _, c in pairs(list) do if c.valid then ch = c; break end end
    end
  end
  if not (ch and ch.valid) then return false, "no character to return to" end
  local ok, err = pcall(function()
    p.set_controller{type = defines.controllers.character, character = ch}
  end)
  if not ok then return false, tostring(err) end
  return true
end

-- Evaluate one player: record each offending state once while it lasts, revert it in block mode.
function M.check_player(p)
  if not (p and p.valid) then return end
  local r = rec()
  local ct = p.controller_type
  local kind
  if ct == defines.controllers.editor then kind = "editor"
  elseif ct == defines.controllers.god then kind = "god"
  elseif p.cheat_mode then kind = "cheat_mode" end
  if ct == defines.controllers.character and p.character and p.character.valid then
    r.last_char[p.index] = p.character
  end
  -- clear "still active" flags for states that are over
  for _, k in ipairs({"editor", "god", "cheat_mode"}) do
    if k ~= kind then r.active[p.index .. ":" .. k] = nil end
  end
  if not kind then return end
  local key = p.index .. ":" .. kind
  local extra
  if not r.active[key] then
    r.active[key] = true
    extra = {}
    record(p.index, p.name, kind, nil, nil, extra)
  end
  if M.mode() == "block" then
    local reverted, why = true, nil
    if kind == "editor" or kind == "god" then reverted, why = return_to_character(p) end
    if p.cheat_mode then pcall(function() p.cheat_mode = false end) end
    if not reverted then
      local inc = rec().incidents[#rec().incidents]
      if inc and inc.kind == kind and inc.player_index == p.index then inc.neutralised = false; inc.reason = why end
    end
  end
end

-- game.console_command_used going true (also catches commands issued before the mod existed).
function M.scan_global()
  local r = rec()
  local ok, used = pcall(function() return game.console_command_used end)
  if ok and used and not r.console_used_seen then
    r.console_used_seen = true
    if not r.lua_seen then
      record(nil, "<неизвестно>", "console_command_used", nil, nil,
             {note = "game.console_command_used is true; no command was observed (earlier than the mod or untracked)"})
    end
  end
end

function M.scan()
  M.scan_global()
  for _, p in pairs(game.players) do M.check_player(p) end
end

-- on_console_command: event = {command, parameters, player_index?}; no player_index = RCON / server console.
function M.on_console_command(event)
  local cmd = tostring(event.command or ""):lower():gsub("^/", "")
  if cmd == "ab" then return end   -- our own bridge command is never flagged
  local p = event.player_index and game.get_player(event.player_index) or nil
  local name = p and p.name or "<rcon>"
  local kind
  if LUA_CMDS[cmd] then kind = "lua_command"; rec().lua_seen = true
  elseif CHEAT_CMDS[cmd] then kind = "cheat_command:" .. CHEAT_CMDS[cmd] end
  if not kind then return end
  record(event.player_index, name, kind, cmd, event.parameters)
  -- The effect of /editor and /cheat may land after this event; check now and again from the
  -- state events and the periodic scan.
  if p then M.check_player(p) end
end

function M.on_player_state_event(event)
  local p = event.player_index and game.get_player(event.player_index) or nil
  if p then M.check_player(p) end
end

function M.on_setting_changed(event)
  if event.setting ~= M.SETTING then return end
  local mode = M.mode()
  local p = event.player_index and game.get_player(event.player_index) or nil
  local r = rec()
  local name = p and p.name or "<rcon>"
  if mode == "record" then
    record(event.player_index, name, "anticheat_setting_changed", nil, nil, {value = mode})
  else
    r.count = r.count + 1
    r.incidents[#r.incidents + 1] = {tick = game.tick, player = name, player_index = event.player_index,
                                     kind = "anticheat_setting_changed", value = mode}
    st.push_event("integrity.setting", {severity = "warning", player = name, value = mode})
  end
end

function M.on_tick(tick)
  if tick % SCAN_EVERY == 0 then M.scan() end
end

-- Read op "integrity.get" (all roles).
function M.get()
  M.scan()
  local r = rec()
  local current = {}
  for key in pairs(r.active) do current[#current + 1] = key end
  table.sort(current)
  local out = {}
  for i, inc in ipairs(r.incidents) do out[i] = inc end
  return {
    tainted = r.tainted, first_taint_tick = r.first_taint_tick, count = r.count,
    mode = M.mode(), incidents = out, active = current,
    console_command_used = (function() local ok, v = pcall(function() return game.console_command_used end); return ok and v or false end)(),
    incident_cap = INCIDENT_CAP,
  }
end

return M
