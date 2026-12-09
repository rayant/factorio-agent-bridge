-- Op handlers for the /ab command. Each handler gets (args, cmd) and returns a
-- JSON-serialisable result or raises via U.fail(code, msg).
-- Hard rule: no create_entity, no item spawning, no teleport.
local ui = require("scripts.ab_ui")
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")
local jobs = require("scripts.ab_jobs")
local reads = require("scripts.ab_reads")
local watch = require("scripts.ab_watch")
local world = require("scripts.ab_world")
local build = require("scripts.ab_build")
local macro = require("scripts.ab_macro")
local blueprint = require("scripts.ab_blueprint")
local anticheat = require("scripts.ab_anticheat")
local view = require("scripts.ab_view")

local OPS = {}
local MAX_REGION = 64
local MAX_REGION_ENTITIES = 2000
local SPEED_MIN, SPEED_MAX = 0.25, 8

local function clock_status()
  local s = st.get()
  return {
    tick = game.tick,
    tick_paused = game.tick_paused,
    ticks_to_run = game.ticks_to_run,
    speed = game.speed,
    on_tick_count = s.on_tick_count,
    last_on_tick = s.last_on_tick,
    cmd_count = s.cmd_count,
  }
end

OPS["ping"] = function(args, cmd)
  return {pong = true, version = st.VERSION, cmd_tick = cmd.tick, clock = clock_status()}
end

OPS["clock.status"] = function() return clock_status() end

OPS["clock.hold"] = function()
  game.tick_paused = true
  game.ticks_to_run = 0
  st.push_event("clock.hold", {tick = game.tick})
  return clock_status()
end

OPS["clock.run"] = function(args)
  local n = tonumber(args.ticks)
  if not n or n < 1 or n > 216000 then U.fail("BAD_ARGS", "ticks must be 1..216000") end
  game.tick_paused = true
  game.ticks_to_run = math.floor(n)
  st.push_event("clock.run", {tick = game.tick, ticks = math.floor(n)})
  return clock_status()
end

OPS["clock.free"] = function(args)
  if args.speed ~= nil then
    local sp = tonumber(args.speed)
    if not sp then U.fail("BAD_ARGS", "speed must be a number") end
    game.speed = math.max(SPEED_MIN, math.min(SPEED_MAX, sp))
  end
  game.ticks_to_run = 0
  game.tick_paused = false
  st.push_event("clock.free", {tick = game.tick, speed = game.speed})
  return clock_status()
end

OPS["state.summary"] = function(args)
  local s = st.get()
  local surfaces = {}
  local players = {}
  local force
  -- 0.9.0: offline players whose character is still in the world are listed too (connected=false)
  for _, pl in pairs(game.players) do
    local p = pl.connected and pl or U.actor(pl)
    if p then
    force = force or p.force
    local ch = p.character
    local entry = {
      index = p.index, name = p.name, connected = pl.connected, controller = U.controller_name(p.controller_type),
      surface = p.surface.name, position = U.rpos(p.position),
      health = ch and ch.health or nil,
      inventory_top = U.inv_top(p.get_main_inventory(), tonumber(args.top) or 10),
      crafting_queue = p.crafting_queue_size,
    }
    players[#players + 1] = entry
    if ch then
      surfaces[p.surface.name] = surfaces[p.surface.name] or {characters = {}}
      local list = surfaces[p.surface.name].characters
      list[#list + 1] = {player = p.index, position = U.rpos(ch.position), health = ch.health}
    end
    end
  end
  force = force or game.forces["player"]
  local research
  if force and force.current_research then
    research = {name = force.current_research.name, progress = U.round(force.research_progress, 3)}
  end
  local evolution = {}
  local enemy = game.forces["enemy"]
  if enemy then
    for _, surf in pairs(game.surfaces) do
      local ok, ev = pcall(enemy.get_evolution_factor, surf)
      if ok and ev then evolution[surf.name] = U.round(ev, 4) end
    end
  end
  local running = 0
  for _, job in pairs(s.jobs) do if jobs.ACTIVE[job.state] then running = running + 1 end end
  return {
    tick = game.tick, clock = clock_status(), players = players, surfaces = surfaces,
    research = research, evolution = evolution, running_jobs = running,
  }
end

OPS["region.query"] = function(args)
  local surface = game.get_surface(args.surface or "nauvis")
  if not surface then U.fail("BAD_ARGS", "unknown surface: " .. tostring(args.surface)) end
  local area = U.area(args.area)
  local w = area.right_bottom.x - area.left_top.x
  local h = area.right_bottom.y - area.left_top.y
  if w > MAX_REGION or h > MAX_REGION then
    U.fail("AREA_TOO_LARGE", "area must be at most " .. MAX_REGION .. "x" .. MAX_REGION)
  end
  local found = surface.find_entities_filtered{area = area}
  local out = {}
  for i, e in ipairs(found) do
    if i > MAX_REGION_ENTITIES then break end
    local row = {n = e.name, t = e.type, p = U.rpos(e.position)}
    if e.supports_direction then row.d = e.direction end
    if e.type == "resource" then row.a = e.amount end
    if e.type == "entity-ghost" then row.g = e.ghost_name end
    out[#out + 1] = row
  end
  return {surface = surface.name, area = area, count = #found,
          truncated = #found > MAX_REGION_ENTITIES, entities = out}
end

OPS["act.walk"] = function(args)
  local p = U.player(args)
  local to = U.pos(args.to, "to")
  local pathfind = args.pathfind ~= false
  local job = jobs.start_walk(p, {
    to = to,
    tol = math.max(0.3, tonumber(args.tolerance) or 0.5),
    timeout = tonumber(args.timeout_ticks) or (pathfind and 7200 or 3600),
    pathfind = pathfind,
  })
  return jobs.view(job)
end

-- Pick the entity at a position: resources first, then any minable entity. When nothing's
-- bounding box contains the point (trees and rocks have small boxes), take the nearest
-- minable entity within 1.5 tiles.
local function entity_at(surface, pos, name)
  local list = surface.find_entities_filtered{position = pos, name = name}
  local best
  for _, e in ipairs(list) do
    if e.minable and e.type ~= "character" then
      if e.type == "resource" then return e end
      best = best or e
    end
  end
  if best then return best end
  local near = surface.find_entities_filtered{position = pos, radius = 1.5, name = name}
  local bd
  for _, e in ipairs(near) do
    if e.minable and e.type ~= "character" and e.type ~= "entity-ghost" then
      local d = U.dist(e.position, pos)
      if not bd or d < bd then best, bd = e, d end
    end
  end
  return best
end

OPS["act.mine"] = function(args)
  local p = U.player(args)
  local pos = U.pos(args.position)
  local e = entity_at(p.surface, pos, args.name)
  if not e then U.fail("NO_ENTITY", "nothing minable at position") end
  local ok, reach = jobs.in_reach(p, e)
  if not ok then
    U.fail("NOT_IN_REACH", string.format("%s at (%g,%g) is %.1f tiles away, reach %.1f%s", e.name,
      e.position.x, e.position.y, U.dist(p.position, e.position), reach or 0,
      e.type == "resource" and " (resources: resource_reach_distance)" or ""))
  end
  local job = jobs.create("mine", p, {
    position = U.rpos(e.position), name = e.name, type = e.type,
    count = math.max(1, math.floor(tonumber(args.count) or 1)),
    timeout = tonumber(args.timeout_ticks) or 3600,
  })
  job.entity = e
  local v = jobs.view(job)
  v.target = {name = e.name, type = e.type, position = U.rpos(e.position)}
  return v
end

OPS["act.craft"] = function(args)
  local p = U.player(args)
  local recipe = args.recipe
  if type(recipe) ~= "string" or not p.force.recipes[recipe] then
    U.fail("BAD_ARGS", "unknown recipe: " .. tostring(recipe))
  end
  if not p.force.recipes[recipe].enabled then U.fail("RECIPE_LOCKED", recipe .. " is not researched") end
  local want = math.max(1, math.floor(tonumber(args.count) or 1))
  local craftable = p.get_craftable_count(recipe)
  if craftable < 1 then U.fail("MISSING_INGREDIENTS", "cannot craft " .. recipe) end
  local started = p.begin_crafting{recipe = recipe, count = math.min(want, craftable)}
  if started < 1 then U.fail("CANNOT_CRAFT", "begin_crafting started 0") end
  local job = jobs.create("craft", p, {
    recipe = recipe, started = started,
    timeout = tonumber(args.timeout_ticks) or 36000,
  })
  local v = jobs.view(job)
  v.requested = want
  v.started = started
  return v
end

OPS["act.build"] = function(args)
  local p = U.player(args)
  local requested = U.pos(args.position)
  local dir = U.direction(args.direction, defines.direction.north)
  local res = build.build(p, args.item or args.name, requested, dir)
  return res
end

local function bp_inventory()
  local s = st.get()
  if not (s.bp_inv and s.bp_inv.valid) then
    s.bp_inv = game.create_inventory(64)
    s.bp_slots = {}
  end
  return s.bp_inv
end

OPS["bp.import"] = function(args)
  if type(args.key) ~= "string" or args.key == "" then U.fail("BAD_ARGS", "key required") end
  if type(args.string) ~= "string" or args.string == "" then U.fail("BAD_ARGS", "string required") end
  local s = st.get()
  local inv = bp_inventory()
  local slot = s.bp_slots[args.key]
  if not slot then
    for i = 1, #inv do
      if not inv[i].valid_for_read then slot = i break end
    end
    if not slot then U.fail("BP_FULL", "blueprint store is full") end
  end
  local stack = inv[slot]
  if stack.valid_for_read then stack.clear() end
  local code = stack.import_stack(args.string)
  if code == 1 or not stack.valid_for_read then
    stack.clear()
    U.fail("BP_IMPORT_FAILED", "import_stack returned " .. tostring(code))
  end
  if not stack.is_blueprint then
    stack.clear()
    U.fail("NOT_BLUEPRINT", "only plain blueprints are supported (not books/planners)")
  end
  s.bp_slots[args.key] = slot
  return {key = args.key, slot = slot, import_code = code,
          setup = stack.is_blueprint_setup(), entities = stack.get_blueprint_entity_count()}
end

OPS["act.ghost"] = function(args)
  local p = U.player(args)
  local s = st.get()
  local slot = s.bp_slots[args.key or ""]
  if not slot then U.fail("NO_BLUEPRINT", "unknown blueprint key: " .. tostring(args.key)) end
  local stack = bp_inventory()[slot]
  if not (stack.valid_for_read and stack.is_blueprint) then U.fail("NO_BLUEPRINT", "slot empty") end
  local mode = defines.build_mode[args.build_mode or "normal"]
  if mode == nil then U.fail("BAD_ARGS", "build_mode must be normal|forced|superforced") end
  local ghosts = stack.build_blueprint{
    surface = p.surface, force = p.force, position = U.pos(args.position),
    direction = U.direction(args.direction, defines.direction.north),
    build_mode = mode, by_player = p, skip_fog_of_war = false,
  }
  local names = {}
  for _, g in ipairs(ghosts) do
    if g.valid then
      local n = g.type == "entity-ghost" and g.ghost_name or g.name
      names[n] = (names[n] or 0) + 1
    end
  end
  st.push_event("bp.ghosts", {key = args.key, count = #ghosts})
  return {key = args.key, ghosts = #ghosts, by_name = names}
end

OPS["save.checkpoint"] = function(args)
  local name = tostring(args.name or ("ab-" .. game.tick))
  if not name:match("^[%w_%-]+$") or #name > 64 then U.fail("BAD_ARGS", "name must be [A-Za-z0-9_-]{1,64}") end
  local method
  if game.is_multiplayer() then
    game.server_save(name)
    method = "server_save"
  else
    game.auto_save(name)
    method = "auto_save"
  end
  st.push_event("save.requested", {name = name, method = method})
  return {name = name, method = method, requested_tick = game.tick}
end

OPS["events.poll"] = function(args)
  local since = math.max(0, math.floor(tonumber(args.since) or 0))
  local limit = math.max(1, math.min(500, math.floor(tonumber(args.limit) or 200)))
  -- Watchdog first, so a condition that just turned on is in this very poll.
  local wok, active = pcall(watch.evaluate)
  pcall(anticheat.scan)
  local events, last, dropped = st.poll_events(since, limit)
  return {events = events, last_seq = last, dropped = dropped,
          watchdog = wok and active or nil, watchdog_error = (not wok) and tostring(active) or nil}
end

-- Integrity record (0.8.0): tainted flag + incident list from the anti-cheat. Read-only, all roles.
OPS["integrity.get"] = function() return anticheat.get() end

OPS["job.status"] = function(args)
  local s = st.get()
  if args.job ~= nil then
    local job = s.jobs[math.floor(tonumber(args.job) or -1)]
    if not job then U.fail("NO_JOB", "job not found: " .. tostring(args.job)) end
    return jobs.view(job)
  end
  local out = {}
  for _, job in pairs(s.jobs) do out[#out + 1] = jobs.view(job) end
  table.sort(out, function(a, b) return a.job < b.job end)
  return {jobs = out}
end

-- 0.8.3: the server's lines for the in-game "Агенты" panel (display only)
OPS["ui.tasks"] = function(args) return ui.set(args) end

OPS["job.cancel"] = function(args)
  return jobs.view(jobs.cancel(math.floor(tonumber(args.job) or -1)))
end

-- Diagnostic for payload-size spikes: returns a string of `bytes` characters.
OPS["debug.echo"] = function(args)
  local n = math.floor(tonumber(args.bytes) or 0)
  if n < 0 or n > 4000000 then U.fail("BAD_ARGS", "bytes must be 0..4000000") end
  local rx = type(args.data) == "string" and #args.data or 0
  return {received = rx, data = string.rep("x", n)}
end

for name, fn in pairs(reads) do OPS[name] = fn end
for name, fn in pairs(world) do OPS[name] = fn end
for name, fn in pairs(macro.OPS) do OPS[name] = fn end
for name, fn in pairs(blueprint.OPS) do OPS[name] = fn end
for name, fn in pairs(view.OPS) do OPS[name] = fn end

return OPS
