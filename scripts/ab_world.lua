-- Mod 0.3.0 ops: tiles.scan, entity.get, recipes.get (read-only), act.transfer,
-- act.set_recipe (world writes through the acting character, reach-checked, conserved),
-- research.set (force research queue).
-- No create_entity, no teleport; item moves only through scripts.ab_transfer.
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")
local transfer = require("scripts.ab_transfer")
local E = require("scripts.ab_entity")

local W = {}

local MAX_TILE_RADIUS = 256
local MAX_TILES = 60000
local TILE_CELL = 4          -- clustering grid (tiles); touching cells form one cluster
local MAX_CLUSTERS = 20

local function context(args)
  local ok, p = pcall(U.player, args)
  if ok and p then return p, p.force, p.surface, p.position end
  return nil, game.forces["player"], game.get_surface("nauvis"), {x = 0, y = 0}
end

local surface_arg = E.surface_arg

---------------------------------------------------------------- tiles.scan

local function is_water(proto)
  local ok, layers = pcall(function()
    local m = proto.collision_mask
    return m and (m.layers or m)
  end)
  if ok and type(layers) == "table" and layers.water_tile then return true end
  return proto.name:find("water", 1, true) ~= nil
end

local KINDS = {water = is_water}

local function tile_names(kind)
  local test = KINDS[kind]
  local names = {}
  for name, proto in pairs(prototypes.tile) do
    if test(proto) then names[#names + 1] = name end
  end
  table.sort(names)
  return names
end

-- Clusters of tiles: tiles bucketed into TILE_CELL x TILE_CELL cells, cells that touch
-- (8-neighbourhood) form one cluster. Per cluster: tile count, nearest tile, bbox.
local function cluster_tiles(tiles, center)
  local cells = {}
  for _, t in ipairs(tiles) do
    local tp = t.position
    local cx, cy = math.floor(tp.x / TILE_CELL), math.floor(tp.y / TILE_CELL)
    local key = cx .. ":" .. cy
    local c = cells[key]
    if not c then
      c = {cx = cx, cy = cy, n = 0, x1 = tp.x, y1 = tp.y, x2 = tp.x, y2 = tp.y}
      cells[key] = c
    end
    c.n = c.n + 1
    if tp.x < c.x1 then c.x1 = tp.x end
    if tp.y < c.y1 then c.y1 = tp.y end
    if tp.x > c.x2 then c.x2 = tp.x end
    if tp.y > c.y2 then c.y2 = tp.y end
    local mid = {x = tp.x + 0.5, y = tp.y + 0.5}
    local d = U.dist(mid, center)
    if not c.best or d < c.best then c.best, c.nearest = d, mid end
  end
  local seen, out = {}, {}
  for key, cell in pairs(cells) do
    if not seen[key] then
      seen[key] = true
      local cl = {tiles = 0, x1 = cell.x1, y1 = cell.y1, x2 = cell.x2, y2 = cell.y2}
      local stack = {cell}
      while #stack > 0 do
        local c = table.remove(stack)
        cl.tiles = cl.tiles + c.n
        if c.x1 < cl.x1 then cl.x1 = c.x1 end
        if c.y1 < cl.y1 then cl.y1 = c.y1 end
        if c.x2 > cl.x2 then cl.x2 = c.x2 end
        if c.y2 > cl.y2 then cl.y2 = c.y2 end
        if not cl.best or c.best < cl.best then cl.best, cl.nearest = c.best, c.nearest end
        for dx = -1, 1 do
          for dy = -1, 1 do
            local k = (c.cx + dx) .. ":" .. (c.cy + dy)
            if not seen[k] and cells[k] then
              seen[k] = true
              stack[#stack + 1] = cells[k]
            end
          end
        end
      end
      out[#out + 1] = {nearest = U.rpos(cl.nearest), distance = U.round(cl.best, 1), tiles = cl.tiles,
                       bbox = {{cl.x1, cl.y1}, {cl.x2 + 1, cl.y2 + 1}}}
    end
  end
  table.sort(out, function(a, b) return a.distance < b.distance end)
  local total = #out
  while #out > MAX_CLUSTERS do table.remove(out) end
  return out, total
end

W["tiles.scan"] = function(args)
  local _, _, psurf, ppos = context(args)
  local surf = surface_arg(args, psurf)
  local center = args.position ~= nil and U.pos(args.position) or ppos
  local radius = math.max(1, math.min(MAX_TILE_RADIUS, tonumber(args.radius) or 64))
  local kinds = type(args.kinds) == "table" and args.kinds or {"water"}
  local out = {surface = surf.name, center = U.rpos(center), radius = radius}
  for _, kind in ipairs(kinds) do
    if not KINDS[kind] then U.fail("BAD_ARGS", "unknown tile kind: " .. tostring(kind) .. " (known: water)") end
    local names = tile_names(kind)
    local clusters, total, found = {}, 0, 0
    if #names > 0 then
      local tiles = surf.find_tiles_filtered{position = center, radius = radius, name = names, limit = MAX_TILES}
      found = #tiles
      clusters, total = cluster_tiles(tiles, center)
    end
    out[kind] = clusters
    out[kind .. "_total"] = {tiles = found, clusters = total, truncated = found >= MAX_TILES}
  end
  return out
end

---------------------------------------------------------------- entity lookup (ab_entity)

local target = E.target
local enum_name = E.enum_name
local inventories = E.inventories
local contents = E.contents

local function describe(e, p)
  local row = {
    name = e.name, type = e.type, unit_number = e.unit_number, position = U.rpos(e.position),
    force = e.force and e.force.name or nil, health = e.health,
  }
  if e.supports_direction then row.direction = e.direction end
  local oks, s = pcall(function() return e.status end)
  if oks then row.status = enum_name(defines.entity_status, s) end
  if e.type == "resource" then row.amount = e.amount end
  local okr, recipe = pcall(function() return e.get_recipe() end)
  if okr and recipe then row.recipe = recipe.name end
  local okc, prog = pcall(function() return e.crafting_progress end)
  if okc and prog then row.crafting_progress = U.round(prog, 3) end
  local inv = {}
  for role, i in pairs(inventories(e)) do
    inv[role] = contents(i)
    if role ~= "modules" then
      inv[role .. "_free_slots"] = i.count_empty_stacks()
    end
  end
  row.inventories = inv
  local okfl, fl = pcall(function() return e.get_fluid_contents() end)
  if okfl and type(fl) == "table" and next(fl) ~= nil then
    local f = {}
    for n, a in pairs(fl) do f[n] = U.round(a, 1) end
    row.fluids = f
  end
  local okm, mt = pcall(function() return e.mining_target end)
  if okm and mt then row.mining_target = {name = mt.name, position = U.rpos(mt.position), amount = mt.amount} end
  local okb, burner = pcall(function() return e.burner end)
  if okb and burner then
    local okcb, cb = pcall(function() return burner.currently_burning end)
    row.burning = okcb and cb and (cb.name and (cb.name.name or cb.name)) or nil
    local okrf, rf = pcall(function() return burner.remaining_burning_fuel end)
    if okrf then row.remaining_fuel_mj = U.round((rf or 0) / 1e6, 2) end
  end
  if p then
    local okreach, reach = pcall(function() return p.can_reach_entity(e) end)
    row.reach = {distance = U.round(U.dist(p.position, e.position), 2), can_reach = okreach and reach or false}
  end
  return row
end

W["entity.get"] = function(args)
  local p = select(1, context(args))
  return describe(target(args, p), p)
end

---------------------------------------------------------------- recipes.get

local hand_craftable = E.hand_craftable

W["recipes.get"] = function(args)
  local p, force = context(args)
  local name = args.name
  if type(name) ~= "string" then U.fail("BAD_ARGS", "name required") end
  local recipe = force.recipes[name]
  if not recipe then U.fail("BAD_ARGS", "unknown recipe: " .. name) end
  local ings, prods = {}, {}
  for _, i in ipairs(recipe.ingredients) do ings[#ings + 1] = {type = i.type, name = i.name, amount = i.amount} end
  for _, pr in ipairs(recipe.products) do
    prods[#prods + 1] = {type = pr.type, name = pr.name, amount = pr.amount, amount_min = pr.amount_min,
                         amount_max = pr.amount_max, probability = pr.probability}
  end
  local okc, cats = pcall(function() return recipe.categories end)
  cats = okc and type(cats) == "table" and cats or {}
  local out = {name = recipe.name, ingredients = ings, products = prods, energy = recipe.energy,
               category = cats[1], categories = cats, enabled = recipe.enabled,
               hand_craftable = hand_craftable(p, recipe)}
  if p and out.hand_craftable then
    local ok, n = pcall(function() return p.get_craftable_count(name) end)
    if ok then out.craftable_now = n end
  end
  return out
end

---------------------------------------------------------------- act.transfer

local PUT_AUTO = {"fuel", "input", "ammo", "chest"}
local TAKE_AUTO = {"output", "chest", "burnt", "fuel", "input", "ammo"}

W["act.transfer"] = function(args)
  local p = U.player(args)
  local e = target(args, p)
  local item = args.item
  if type(item) ~= "string" or not prototypes.item[item] then U.fail("BAD_ARGS", "unknown item: " .. tostring(item)) end
  local dir = args.direction or "put"
  if dir ~= "put" and dir ~= "take" then U.fail("BAD_ARGS", "direction must be put|take") end
  if not p.can_reach_entity(e) then
    U.fail("NOT_IN_REACH", string.format("%s is %.1f tiles away, reach %s", e.name, U.dist(p.position, e.position),
      tostring(p.reach_distance)))
  end
  local main = p.get_main_inventory()
  if not main then U.fail("NO_CHARACTER", "player has no main inventory") end
  local roles = inventories(e)
  local want = args.inventory or "auto"
  local inv, role
  if want == "auto" then
    local order = dir == "put" and PUT_AUTO or TAKE_AUTO
    for _, r in ipairs(order) do
      local cand = roles[r]
      if cand then
        local fits = dir == "put" and cand.get_insertable_count(item) > 0 or dir == "take" and cand.get_item_count(item) > 0
        if fits then inv, role = cand, r break end
      end
    end
    if not inv then
      U.fail("NO_INVENTORY", string.format("%s has no inventory that can %s %s", e.name,
        dir == "put" and "accept" or "give", item))
    end
  else
    inv, role = roles[want], want
    if not inv then U.fail("NO_INVENTORY", e.name .. " has no " .. tostring(want) .. " inventory") end
  end
  local count = args.count ~= nil and math.floor(tonumber(args.count) or 0) or nil
  if count ~= nil and count < 1 then U.fail("BAD_ARGS", "count must be >= 1") end
  local src, dst = main, inv
  if dir == "take" then src, dst = inv, main end
  count = count or src.get_item_count(item)
  local moved, why = transfer.move(src, dst, item, count,
    {direction = dir, entity = e.name, unit_number = e.unit_number, inventory = role})
  return {moved = moved, requested = count, item = item, direction = dir, inventory = role, reason = why,
          entity = {name = e.name, unit_number = e.unit_number, position = U.rpos(e.position)},
          player_has = main.get_item_count(item), entity_has = inv.get_item_count(item)}
end

---------------------------------------------------------------- act.set_recipe

W["act.set_recipe"] = function(args)
  local p = U.player(args)
  local e = target(args, p)
  if e.type ~= "assembling-machine" then
    U.fail("BAD_ARGS", e.name .. " (" .. e.type .. ") has no settable recipe")
  end
  if not p.can_reach_entity(e) then U.fail("NOT_IN_REACH", e.name .. " out of reach") end
  local name = args.recipe
  if name ~= nil and name ~= "" then
    local r = p.force.recipes[name]
    if not r then U.fail("BAD_ARGS", "unknown recipe: " .. tostring(name)) end
    if not r.enabled then U.fail("RECIPE_LOCKED", name .. " is not researched") end
    local cats = e.prototype.crafting_categories or {}
    local okc, rc = pcall(function() return r.categories end)
    local fits = false
    for _, c in ipairs(okc and rc or {}) do if cats[c] then fits = true end end
    if not fits then U.fail("BAD_RECIPE", name .. " cannot be made in " .. e.name) end
  else
    name = nil
  end
  local okr, cur = pcall(function() return e.get_recipe() end)
  local current = okr and cur and cur.name or nil
  if current == name then
    return {entity = {name = e.name, unit_number = e.unit_number, position = U.rpos(e.position)},
            recipe = name, previous = current, changed = false, returned = {}}
  end
  -- Never let the engine drop items on the floor: the machine must be empty first.
  for role, inv in pairs(inventories(e)) do
    if role ~= "modules" and not inv.is_empty() then
      U.fail("NOT_EMPTY", "take the items out of the " .. role .. " inventory first (act.transfer take)")
    end
  end
  local removed = e.set_recipe(name)
  local returned = transfer.restore(p.get_main_inventory(), removed)
  st.push_event("act.set_recipe", {unit_number = e.unit_number, recipe = name, previous = current})
  return {entity = {name = e.name, unit_number = e.unit_number, position = U.rpos(e.position)},
          recipe = name, previous = current, changed = true, returned = returned}
end

---------------------------------------------------------------- research.set

W["research.set"] = function(args)
  local _, force = context(args)
  if type(args.queue) ~= "table" then U.fail("BAD_ARGS", "queue must be a list of technology names") end
  local list, rejected = {}, {}
  for _, name in ipairs(args.queue) do
    local t = type(name) == "string" and force.technologies[name] or nil
    if not t then
      rejected[#rejected + 1] = {name = tostring(name), reason = "unknown"}
    elseif t.researched then
      rejected[#rejected + 1] = {name = name, reason = "already researched"}
    elseif (function() local ok, tr = pcall(function() return t.prototype.research_trigger end); return ok and tr end)() then
      rejected[#rejected + 1] = {name = name, reason = "trigger technology: opens by meeting its condition in play (see research.get available)"}
    else
      list[#list + 1] = name
    end
  end
  local ok, err = pcall(function() force.research_queue = list end)
  if not ok then U.fail("RESEARCH_FAILED", tostring(err)) end
  local queue = {}
  local okq, q = pcall(function() return force.research_queue end)
  for _, t in ipairs(okq and q or {}) do queue[#queue + 1] = type(t) == "string" and t or t.name end
  local inq = {}
  for _, n in ipairs(queue) do inq[n] = true end
  for _, n in ipairs(list) do
    if not inq[n] then rejected[#rejected + 1] = {name = n, reason = "refused by the game: prerequisites not researched or disabled (see research.get available)"} end
  end
  st.push_event("research.set", {queue = queue})
  return {queue = queue, rejected = rejected, current = force.current_research and force.current_research.name or nil}
end

return W
