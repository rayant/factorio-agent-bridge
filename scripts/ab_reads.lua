-- Read-only ops (mod 0.2.0): research, production flows, power, alerts, enemies,
-- resources, inventory. Nothing here changes the game state.
local U = require("scripts.ab_util")
local E = require("scripts.ab_entity")

local R = {}

local MAX_SCAN_RADIUS = 512
local MAX_RES_RADIUS = 160
local MAX_FLOW_ITEMS = 60

-- Acting force/surface/position: the acting player if there is one, else force "player" on nauvis.
local function context(args)
  local ok, p = pcall(U.player, args)
  if ok and p then
    return p, p.force, p.surface, p.position
  end
  return nil, game.forces["player"], game.get_surface("nauvis"), {x = 0, y = 0}
end

local function surface_arg(args, default)
  if args.surface == nil then return default end
  local s = game.get_surface(args.surface)
  if not s then U.fail("BAD_ARGS", "unknown surface: " .. tostring(args.surface)) end
  return s
end

local function center_arg(args, default)
  if args.position ~= nil then return U.pos(args.position) end
  return default
end

---------------------------------------------------------------- research.get

R["research.get"] = function(args)
  local _, force = context(args)
  local cur = force.current_research
  local queue = {}
  local ok, q = pcall(function() return force.research_queue end)
  if ok and q then
    for i, t in ipairs(q) do
      if i > 10 then break end
      queue[#queue + 1] = type(t) == "string" and t or t.name
    end
  end
  local researched, total = 0, 0
  for _, t in pairs(force.technologies) do
    total = total + 1
    if t.researched then researched = researched + 1 end
  end
  local current
  if cur then
    current = {name = cur.name, level = cur.level, progress = U.round(force.research_progress, 4),
               units = cur.research_unit_count}
  end
  -- 0.8.3 (live 2026-12-07: the lead queued automation/logistics again and again, refused each time):
  -- what can be started now. Space Age opens its first technologies by a trigger (craft / build /
  -- mine ...), not by labs; a trigger technology cannot be queued, its condition must be met in play.
  local available = {}
  for name, t in pairs(force.technologies) do
    if not t.researched and t.enabled then
      local ready = true
      for _, pre in pairs(t.prerequisites) do
        if not pre.researched then ready = false break end
      end
      if ready then
        local a = {name = name}
        local okt, trig = pcall(function() return t.prototype.research_trigger end)
        if okt and trig then
          a.trigger = {type = trig.type, item = trig.item and (type(trig.item) == "table" and trig.item.name or trig.item),
                       entity = trig.entity and (type(trig.entity) == "table" and trig.entity.name or trig.entity),
                       count = trig.count}
          a.how = "trigger: meet the condition in play (cannot be queued)"
        else
          local ing = {}
          for _, i in ipairs(t.research_unit_ingredients or {}) do ing[#ing + 1] = i.name end
          a.units, a.packs = t.research_unit_count, ing
          a.how = "labs: queue with research.set"
        end
        available[#available + 1] = a
      end
    end
  end
  table.sort(available, function(x, y) return x.name < y.name end)
  while #available > 25 do table.remove(available) end
  return {current = current, queue = queue, researched = researched, total = total, available = available}
end

---------------------------------------------------------------- flows.get

local WINDOWS = {
  ["5s"] = "five_seconds", ["1m"] = "one_minute", ["10m"] = "ten_minutes", ["1h"] = "one_hour",
  ["10h"] = "ten_hours",
}

-- Per-minute production (input) and consumption (output) of items from the force's item
-- production statistics, averaged over the window. Item statistics are per-minute values.
R["flows.get"] = function(args)
  local _, force, psurf = context(args)
  local win = args.window or "10m"
  local pname = WINDOWS[win]
  if not pname then U.fail("BAD_ARGS", "window must be one of 5s|1m|10m|1h|10h") end
  local precision = defines.flow_precision_index[pname]
  local surfaces = {}
  if args.surface ~= nil then
    surfaces[1] = surface_arg(args)
  elseif args.all_surfaces then
    for _, s in pairs(game.surfaces) do surfaces[#surfaces + 1] = s end
  else
    surfaces[1] = psurf
  end
  local wanted = nil
  if type(args.items) == "table" then
    wanted = {}
    for _, n in ipairs(args.items) do
      if type(n) == "string" and prototypes.item[n] then wanted[#wanted + 1] = n end
    end
  end
  local out = {}
  for _, surf in ipairs(surfaces) do
    local stats = force.get_item_production_statistics(surf)
    local names = wanted
    if not names then
      names = {}
      for n in pairs(stats.input_counts) do names[#names + 1] = n end
      for n in pairs(stats.output_counts) do
        if stats.input_counts[n] == nil then names[#names + 1] = n end
      end
    end
    local produced, consumed, n = {}, {}, 0
    for _, name in ipairs(names) do
      local pin = stats.get_flow_count{name = name, category = "input", precision_index = precision}
      local pout = stats.get_flow_count{name = name, category = "output", precision_index = precision}
      if wanted or pin > 0.001 or pout > 0.001 then
        n = n + 1
        if n > MAX_FLOW_ITEMS then break end
        produced[name] = U.round(pin, 2)
        consumed[name] = U.round(pout, 2)
      end
    end
    out[surf.name] = {produced = produced, consumed = consumed}
  end
  return {window = win, unit = "per_minute", surfaces = out}
end

---------------------------------------------------------------- power.get

local CONSUMER_SKIP = {
  ["electric-pole"] = true, ["generator"] = true, ["solar-panel"] = true, ["accumulator"] = true,
  ["burner-generator"] = true, ["fusion-generator"] = true, ["lightning-attractor"] = true,
}

-- Electric network around a pole: the pole at args.position, else the pole nearest to the
-- acting character (within args.radius, default 32). Electric network statistics are
-- per-tick energy values (J/tick) -> MW = x * 60 / 1e6.
R["power.get"] = function(args)
  local _, force, psurf, ppos = context(args)
  local surf = surface_arg(args, psurf)
  local center = center_arg(args, ppos)
  local radius = math.min(64, tonumber(args.radius) or 32)
  local poles = surf.find_entities_filtered{position = center, radius = radius, type = "electric-pole",
                                            force = force}
  local pole, best
  for _, e in ipairs(poles) do
    local d = U.dist(e.position, center)
    if not best or d < best then pole, best = e, d end
  end
  if not pole then
    return {network = nil, reason = "no electric pole within " .. radius .. " tiles"}
  end
  local stats = pole.electric_network_statistics
  local p_name = defines.flow_precision_index.five_seconds
  local produced_j, consumed_j = 0, 0
  local producers, consumers = {}, {}
  for name in pairs(stats.output_counts) do
    local v = stats.get_flow_count{name = name, category = "output", precision_index = p_name}
    produced_j = produced_j + v
    if v > 0 then producers[name] = U.round(v * 60 / 1e6, 3) end
  end
  for name in pairs(stats.input_counts) do
    local v = stats.get_flow_count{name = name, category = "input", precision_index = p_name}
    consumed_j = consumed_j + v
    if v > 0 then consumers[name] = U.round(v * 60 / 1e6, 3) end
  end
  -- Satisfaction estimate: share of sampled consumers on this network that are not starved.
  local net_id = pole.electric_network_id
  local sampled, starved = 0, 0
  local st = defines.entity_status
  local near = surf.find_entities_filtered{position = pole.position, radius = 48, force = force}
  for _, e in ipairs(near) do
    if sampled >= 400 then break end
    if not CONSUMER_SKIP[e.type] and e.electric_network_id == net_id then
      local s = e.status
      if s ~= nil then
        sampled = sampled + 1
        if s == st.low_power or s == st.no_power then starved = starved + 1 end
      end
    end
  end
  return {
    network = net_id, pole = {name = pole.name, position = U.rpos(pole.position)},
    produced_mw = U.round(produced_j * 60 / 1e6, 3), consumed_mw = U.round(consumed_j * 60 / 1e6, 3),
    satisfaction = sampled > 0 and U.round((sampled - starved) / sampled, 3) or nil,
    sampled = sampled, starved = starved, producers = producers, consumers = consumers,
  }
end

---------------------------------------------------------------- alerts.get

local function alert_type_name(v)
  for name, val in pairs(defines.alert_type) do
    if val == v then return name end
  end
  return tostring(v)
end

R["alerts.get"] = function(args)
  local p = U.player(args)
  local all = p.get_alerts{}
  local out, n = {}, 0
  local limit = math.max(1, math.min(200, math.floor(tonumber(args.limit) or 50)))
  for surface_index, by_type in pairs(all) do
    local s = game.get_surface(surface_index)
    for atype, list in pairs(by_type) do
      for _, a in ipairs(list) do
        n = n + 1
        if #out < limit then
          local row = {type = alert_type_name(atype), surface = s and s.name or surface_index, tick = a.tick}
          if a.target and a.target.valid then
            row.entity = a.target.name
            row.position = U.rpos(a.target.position)
          elseif a.position then
            row.position = U.rpos(a.position)
          end
          if a.prototype then row.prototype = a.prototype.name end
          out[#out + 1] = row
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.tick > b.tick end)
  return {count = n, alerts = out}
end

---------------------------------------------------------------- enemies.scan

-- Greedy clustering: an entity joins the first cluster whose seed is within `gap` tiles.
local function cluster(points, gap)
  local clusters = {}
  for _, pt in ipairs(points) do
    local home
    for _, c in ipairs(clusters) do
      if U.dist(c.seed, pt.position) <= gap then home = c break end
    end
    if not home then
      home = {seed = pt.position, members = {}}
      clusters[#clusters + 1] = home
    end
    home.members[#home.members + 1] = pt
  end
  return clusters
end

-- 0.7.0: enemy units that are heading for our buildings, grouped by their unit group (LuaCommandable
-- .parent_group). BEST EFFORT, read-only: relies on LuaEntity.commandable / LuaCommandable.command whose
-- fields depend on the command type (see the Factorio 2.x runtime docs); anything unreadable is skipped.
-- A group counts as `toward_own` when the destination (or target entity) of its command lies within
-- ATTACK_NEAR_OWN tiles of one of our entities. Wandering groups (no command) are reported with
-- toward_own=false. The whole thing is wrapped in pcall by the caller.
local ATTACK_SCAN_MAX_RADIUS = 128
local ATTACK_NEAR_OWN = 40
local ATTACK_MAX_UNITS = 400
local ATTACK_MAX_GROUPS = 20

local function command_target(cmd)
  if type(cmd) ~= "table" then return nil end
  local ok, dest = pcall(function()
    if cmd.destination then return cmd.destination end
    if cmd.destination_entity and cmd.destination_entity.valid then return cmd.destination_entity.position end
    if cmd.target and cmd.target.valid then return cmd.target.position end
    return nil
  end)
  if ok and dest then return U.pos(dest) end
  return nil
end

local function attack_groups(surf, force, center, radius)
  local units = surf.find_enemy_units(center, math.min(radius, ATTACK_SCAN_MAX_RADIUS), force)
  local groups, order = {}, {}
  for i, u in ipairs(units) do
    if i > ATTACK_MAX_UNITS then break end
    local okc, c = pcall(function() return u.commandable end)
    if okc and c and c.valid then
      local g = c
      local okp, parent = pcall(function() return c.parent_group end)
      if okp and parent and parent.valid then g = parent end
      local gid = g.unique_id or ("u" .. tostring(u.unit_number or i))
      local row = groups[gid]
      if not row then
        local okcmd, cmd = pcall(function() return g.command end)
        local dest = okcmd and command_target(cmd) or nil
        local okst, state = pcall(function() return g.state end)
        row = {id = gid, size = 0, position = U.rpos(g.position or u.position),
               state = okst and state and E.enum_name(defines.group_state, state) or nil,
               command = okcmd and cmd and type(cmd) == "table" and E.enum_name(defines.command, cmd.type) or nil,
               destination = dest and U.rpos(dest) or nil, toward_own = false}
        if dest then
          local ok2, near = pcall(surf.find_entities_filtered, {position = dest, radius = ATTACK_NEAR_OWN,
                                                                force = force, limit = 1})
          row.toward_own = ok2 and near and #near > 0 or false
        end
        groups[gid] = row
        order[#order + 1] = gid
      end
      row.size = row.size + 1
    end
  end
  local out = {}
  for _, gid in ipairs(order) do out[#out + 1] = groups[gid] end
  table.sort(out, function(a, b)
    if a.toward_own ~= b.toward_own then return a.toward_own end
    return a.size > b.size
  end)
  local total = #out
  while #out > ATTACK_MAX_GROUPS do table.remove(out) end
  return out, total
end

R["enemies.scan"] = function(args)
  local _, force, psurf, ppos = context(args)
  local surf = surface_arg(args, psurf)
  local center = center_arg(args, ppos)
  local radius = math.max(8, math.min(MAX_SCAN_RADIUS, tonumber(args.radius) or 160))
  local found = surf.find_entities_filtered{position = center, radius = radius, force = "enemy",
                                            type = {"unit-spawner", "turret"}}
  local pts = {}
  for _, e in ipairs(found) do
    pts[#pts + 1] = {position = e.position, type = e.type, name = e.name}
  end
  local clusters = {}
  for _, c in ipairs(cluster(pts, 24)) do
    local sx, sy, spawners, worms = 0, 0, 0, 0
    local names = {}
    for _, m in ipairs(c.members) do
      sx, sy = sx + m.position.x, sy + m.position.y
      if m.type == "unit-spawner" then spawners = spawners + 1 else worms = worms + 1 end
      names[m.name] = (names[m.name] or 0) + 1
    end
    local pos = {x = sx / #c.members, y = sy / #c.members}
    clusters[#clusters + 1] = {position = U.rpos(pos), distance = U.round(U.dist(pos, center), 1),
                               spawners = spawners, worms = worms, names = names}
  end
  table.sort(clusters, function(a, b) return a.distance < b.distance end)
  while #clusters > 30 do table.remove(clusters) end
  local evolution
  local enemy = game.forces["enemy"]
  if enemy then
    local ok, ev = pcall(enemy.get_evolution_factor, surf)
    if ok then evolution = U.round(ev, 4) end
  end
  local units = surf.find_enemy_units(center, math.min(radius, 64), force)
  local groups, groups_total, groups_err
  do
    local okg, g, t = pcall(attack_groups, surf, force, center, radius)
    if okg then groups, groups_total = g, t else groups_err = tostring(g):sub(1, 200) end
  end
  return {
    surface = surf.name, center = U.rpos(center), radius = radius, evolution = evolution,
    pollution = U.round(surf.get_pollution(center), 2), clusters = clusters,
    total = #found, units_near = #units,
    attack_groups = groups, attack_groups_total = groups_total, attack_groups_error = groups_err,
  }
end

---------------------------------------------------------------- resources.scan

-- Resource patches: tiles of the same resource that touch (8-neighbourhood, gap <= 1 tile)
-- form one patch.
R["resources.scan"] = function(args)
  local _, _, psurf, ppos = context(args)
  local surf = surface_arg(args, psurf)
  local center = center_arg(args, ppos)
  local radius = math.max(4, math.min(MAX_RES_RADIUS, tonumber(args.radius) or 64))
  local found = surf.find_entities_filtered{position = center, radius = radius, type = "resource"}
  local grid = {}   -- name -> "x:y" -> entity row
  for _, e in ipairs(found) do
    local name = e.name
    grid[name] = grid[name] or {}
    local tx, ty = math.floor(e.position.x), math.floor(e.position.y)
    grid[name][tx .. ":" .. ty] = {x = tx, y = ty, a = e.amount}
  end
  local patches = {}
  for name, cells in pairs(grid) do
    local seen = {}
    for key, cell in pairs(cells) do
      if not seen[key] then
        seen[key] = true
        local stack = {cell}
        local p = {name = name, tiles = 0, amount = 0, x1 = cell.x, y1 = cell.y, x2 = cell.x, y2 = cell.y,
                   sx = 0, sy = 0}
        while #stack > 0 do
          local c = table.remove(stack)
          p.tiles = p.tiles + 1
          p.amount = p.amount + (c.a or 0)
          p.sx, p.sy = p.sx + c.x, p.sy + c.y
          if c.x < p.x1 then p.x1 = c.x end
          if c.y < p.y1 then p.y1 = c.y end
          if c.x > p.x2 then p.x2 = c.x end
          if c.y > p.y2 then p.y2 = c.y end
          for dx = -2, 2 do
            for dy = -2, 2 do
              local k = (c.x + dx) .. ":" .. (c.y + dy)
              if not seen[k] and cells[k] then
                seen[k] = true
                stack[#stack + 1] = cells[k]
              end
            end
          end
        end
        local cpos = {x = p.sx / p.tiles + 0.5, y = p.sy / p.tiles + 0.5}
        patches[#patches + 1] = {
          name = name, tiles = p.tiles, amount = p.amount, center = U.rpos(cpos),
          bbox = {{p.x1, p.y1}, {p.x2 + 1, p.y2 + 1}},
          distance = U.round(U.dist(cpos, center), 1),
        }
      end
    end
  end
  table.sort(patches, function(a, b) return a.distance < b.distance end)
  while #patches > 40 do table.remove(patches) end
  return {surface = surf.name, center = U.rpos(center), radius = radius, patches = patches,
          resource_tiles = #found}
end

---------------------------------------------------------------- inventory.get

R["inventory.get"] = function(args)
  local p = U.player(args)
  local inv = p.get_main_inventory()
  if not inv then U.fail("NO_CHARACTER", "player has no main inventory") end
  local items = {}
  for _, it in ipairs(inv.get_contents()) do
    items[#items + 1] = {name = it.name, q = it.quality, n = it.count}
  end
  table.sort(items, function(a, b) return a.name < b.name end)
  local cursor
  local cs = p.cursor_stack
  if cs and cs.valid_for_read then cursor = {name = cs.name, n = cs.count} end
  local queue = {}
  for _, q in ipairs(p.crafting_queue or {}) do
    queue[#queue + 1] = {recipe = q.recipe, n = q.count}
  end
  return {player = p.index, items = items, slots = #inv, free_slots = inv.count_empty_stacks(),
          cursor = cursor, crafting_queue = queue}
end

return R
