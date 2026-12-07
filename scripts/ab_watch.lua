-- Alarm events and the state watchdog (mod 0.2.0).
-- Alarms are pushed into the ring buffer from game events. The watchdog is evaluated on
-- every events.poll (not in on_tick), so it also works while the game is paused. It is
-- edge-triggered: an event when a condition turns on ("watchdog.<key>") and when it
-- clears ("watchdog.cleared"), never once per poll.
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")

local M = {}

local DAMAGE_THROTTLE = 600   -- ticks between player.damaged alarms per player
local LOW_HEALTH = 0.5        -- character health fraction
local ENEMY_RADIUS = 48       -- enemy units this close to a character -> watchdog

local function storage_watch()
  local s = st.get()
  s.watch = s.watch or {}
  s.damage_tick = s.damage_tick or {}
  return s
end

function M.on_entity_died(event)
  local e = event.entity
  if not (e and e.valid and e.force and e.force.name == "player") then return end
  local killer = event.force and event.force.name or nil
  local cause = event.cause and event.cause.valid and event.cause.name or nil
  st.push_event("entity.died", {
    name = e.name, type = e.type, position = U.rpos(e.position), surface = e.surface.name,
    killer_force = killer, cause = cause, by_enemy = killer == "enemy",
  })
end

function M.on_character_damaged(event)
  local e = event.entity
  if not (e and e.valid) then return end
  local p = e.player
  local idx = p and p.index or 0
  local s = storage_watch()
  local last = s.damage_tick[idx]
  if last and game.tick - last < DAMAGE_THROTTLE then return end
  s.damage_tick[idx] = game.tick
  st.push_event("player.damaged", {
    player = idx, health = U.round(event.final_health, 1), damage = U.round(event.final_damage_amount, 1),
    cause = event.cause and event.cause.valid and event.cause.name or nil,
    position = U.rpos(e.position),
  })
end

function M.on_player_died(event)
  local cause = event.cause and event.cause.valid and event.cause.name or nil
  st.push_event("player.died", {player = event.player_index, cause = cause})
end

-- Evaluate conditions; returns the table of currently active keys (for the poll result).
function M.evaluate()
  local s = storage_watch()
  local now = {}
  local details = {}
  local force = game.forces["player"]
  if force and force.current_research == nil then
    now["research_idle"] = true
    details["research_idle"] = {}
  end
  for _, p in pairs(game.connected_players) do
    local ch = p.character
    if not ch then
      -- ghost controller = dead and waiting to respawn (editor/god/spectator are deliberate)
      if p.controller_type == defines.controllers.ghost then
        local k = "no_character:" .. p.index
        now[k] = true
        details[k] = {player = p.index}
      end
    else
      local maxh = ch.max_health
      if maxh and maxh > 0 and ch.health / maxh < LOW_HEALTH then
        local k = "low_health:" .. p.index
        now[k] = true
        details[k] = {player = p.index, health = U.round(ch.health, 1), max = maxh}
      end
      local units = ch.surface.find_enemy_units(ch.position, ENEMY_RADIUS, p.force)
      if #units > 0 then
        local k = "enemies_near:" .. p.index
        now[k] = true
        details[k] = {player = p.index, units = #units, radius = ENEMY_RADIUS}
      end
    end
  end
  for k in pairs(now) do
    if not s.watch[k] then
      local kind = k:match("^([%w_]+)")
      st.push_event("watchdog." .. kind, details[k])
    end
  end
  for k in pairs(s.watch) do
    if not now[k] then st.push_event("watchdog.cleared", {key = k}) end
  end
  s.watch = now
  local active = {}
  for k in pairs(now) do active[#active + 1] = k end
  table.sort(active)
  return active
end

return M
