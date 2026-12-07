-- Blueprint geometry and the site search (0.5.0).
--
--   M.decode(string)       blueprint string -> plain entity list (import_stack into a scratch inventory)
--   M.prepare(list)        sizes, items, bounding box and the integer anchor offset
--   M.place_at(bp, ax, ay, d)   world entities for anchor (ax, ay) and whole-blueprint rotation d
--   M.fits(...)            every entity passes LuaSurface.can_place_entity
--   site.find{string|size, near, radius, needs, direction}   READ: candidate anchors, builds nothing
--
-- Anchor convention (used by macro.place_blueprint AND site.find, so they always agree):
-- the blueprint's bounding box (entity footprints, unrotated) has a centre; that centre rounded to
-- integer tile coordinates is the anchor point `c`. Placing at position P (rounded to integers) at
-- rotation d puts world = P + R_d(entity.position - c). Integer translation keeps every entity on its
-- own grid (odd sizes on tile centres, even sizes on tile borders), also after a quarter turn.
-- Directions (2.x, 16-way): north 0, east 4, south 8, west 12; rotation d (0|4|8|12) is clockwise:
-- (x, y) -> d=4: (-y, x), d=8: (-x, -y), d=12: (y, -x); entity direction -> (dir + d) % 16.
-- Read-only except the scratch inventory; no entity is created here.
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")

local M = {OPS = {}}
local OPS = M.OPS

M.MAX_ENTITIES = 300
local CHECK_BUDGET = 12000      -- can_place_entity calls per site.find
local WANT = 5                  -- candidates returned
local MAX_RADIUS = 96
local ROTATIONS = {0, 4, 8, 12}

---------------------------------------------------------------- decode / prepare

local function scratch()
  local s = st.get()
  if not (s.bpd_inv and s.bpd_inv.valid) then s.bpd_inv = game.create_inventory(1) end
  return s.bpd_inv
end

local function clean(v)
  if v == 0 then return 0 end   -- no "-0" in JSON
  return v
end

-- Blueprint string -> list of {name, x, y, dir, recipe, type}; raises U.fail on a bad string.
function M.decode(str)
  if type(str) ~= "string" or str == "" then U.fail("BAD_ARGS", "blueprint string required") end
  local stack = scratch()[1]
  if stack.valid_for_read then stack.clear() end
  local code = stack.import_stack(str)
  if code == 1 or not stack.valid_for_read then
    stack.clear()
    U.fail("BP_IMPORT_FAILED", "import_stack returned " .. tostring(code))
  end
  if not stack.is_blueprint then
    stack.clear()
    U.fail("NOT_BLUEPRINT", "only plain blueprints are supported (not books/planners)")
  end
  local raw = stack.get_blueprint_entities()
  stack.clear()
  if type(raw) ~= "table" or #raw == 0 then U.fail("BP_EMPTY", "the blueprint has no entities") end
  if #raw > M.MAX_ENTITIES then
    U.fail("BP_TOO_BIG", string.format("%d entities, at most %d", #raw, M.MAX_ENTITIES))
  end
  local list = {}
  for i, e in ipairs(raw) do
    local pos = e.position
    list[i] = {name = e.name, x = pos.x or pos[1], y = pos.y or pos[2], dir = e.direction or 0,
               recipe = e.recipe, type = e.type}
  end
  return list
end

local function swapped(dir)
  return dir % 8 == 4     -- east / west: width and height trade places
end

local function proto_of(name)
  local ok, pr = pcall(function() return prototypes.entity[name] end)
  if ok and pr then return pr end
  return nil
end

function M.uses_fuel(proto)
  local ok, bp = pcall(function() return proto.burner_prototype end)
  return ok and bp ~= nil and bp ~= false
end

-- Adds footprint, item and kind to every entity; returns {ents, cx, cy, w, h, items, fuel_entities, n}.
function M.prepare(list)
  local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
  local items, fuel_n = {}, 0
  for _, e in ipairs(list) do
    local pr = proto_of(e.name)
    if not pr then U.fail("BP_UNKNOWN_ENTITY", "unknown entity in the blueprint: " .. tostring(e.name)) end
    e.proto = pr
    e.tw, e.th = pr.tile_width or 1, pr.tile_height or 1
    local w, h = e.tw, e.th
    if swapped(e.dir) then w, h = h, w end
    e.w, e.h = w, h
    e.ptype = pr.type
    local its = pr.items_to_place_this
    e.item = its and its[1] and its[1].name or nil
    if not e.item then U.fail("BP_NOT_PLACEABLE", "no item places " .. e.name) end
    items[e.item] = (items[e.item] or 0) + ((its[1].count or 1))
    e.fuel = M.uses_fuel(pr)
    if e.fuel then fuel_n = fuel_n + 1 end
    minx = math.min(minx, e.x - w / 2)
    maxx = math.max(maxx, e.x + w / 2)
    miny = math.min(miny, e.y - h / 2)
    maxy = math.max(maxy, e.y + h / 2)
  end
  local cx = math.floor((minx + maxx) / 2 + 0.5)
  local cy = math.floor((miny + maxy) / 2 + 0.5)
  return {ents = list, cx = cx, cy = cy, w = maxx - minx, h = maxy - miny, items = items, fuel_entities = fuel_n,
          n = #list}
end

-- quarter-turn clockwise by d (0|4|8|12)
function M.rot(x, y, d)
  if d == 0 then return x, y end
  if d == 4 then return -y, x end
  if d == 8 then return -x, -y end
  return y, -x
end

-- World entity for blueprint entity `e` at anchor (ax, ay), rotation d.
function M.world_of(bp, e, ax, ay, d)
  local rx, ry = M.rot(e.x - bp.cx, e.y - bp.cy, d)
  return {x = clean(ax + rx), y = clean(ay + ry), dir = (e.dir + d) % 16}
end

function M.place_at(bp, ax, ay, d)
  local out = {}
  for i, e in ipairs(bp.ents) do
    local w = M.world_of(bp, e, ax, ay, d)
    w.ent = e
    w.i = i
    out[i] = w
  end
  return out
end

-- Rotation argument: nil -> default, name or number that is a multiple of 4 (0|4|8|12).
function M.rotation_arg(v, default)
  if v == nil then return default end
  local d = U.direction(v, default)
  if d ~= 0 and d ~= 4 and d ~= 8 and d ~= 12 then
    U.fail("BAD_ARGS", "direction must be 0|4|8|12 (north|east|south|west)")
  end
  return d
end

function M.can_place(surface, force, name, x, y, dir)
  local ok, res = pcall(function()
    return surface.can_place_entity{name = name, position = {x = x, y = y}, direction = dir, force = force,
                                    build_check_type = defines.build_check_type.manual}
  end)
  return ok and res == true
end

-- Tile-dependent entities are checked first (fail fast) and again by macro.place_blueprint up front.
local TILE_DEPENDENT = {["offshore-pump"] = true, ["mining-drill"] = true, ["pumpjack"] = true}
M.TILE_DEPENDENT = TILE_DEPENDENT

-- Check order: tile-dependent first, then the biggest footprints (a miss is found early).
local function check_order(bp)
  if bp.order then return bp.order end
  local idx = {}
  for i = 1, bp.n do idx[i] = i end
  table.sort(idx, function(a, b)
    local ea, eb = bp.ents[a], bp.ents[b]
    local ta, tb = TILE_DEPENDENT[ea.ptype] and 1 or 0, TILE_DEPENDENT[eb.ptype] and 1 or 0
    if ta ~= tb then return ta > tb end
    local aa, ab = ea.w * ea.h, eb.w * eb.h
    if aa ~= ab then return aa > ab end
    return a < b
  end)
  bp.order = idx
  return idx
end

-- Every entity passes can_place_entity. Returns (true) or (false, entity, world position).
function M.fits(surface, force, bp, ax, ay, d, counter)
  for _, i in ipairs(check_order(bp)) do
    local e = bp.ents[i]
    local w = M.world_of(bp, e, ax, ay, d)
    if counter then counter.n = counter.n + 1 end
    if not M.can_place(surface, force, e.name, w.x, w.y, w.dir) then return false, e, w end
  end
  return true
end

---------------------------------------------------------------- site.find

local function water_names()
  local names = {}
  for name, proto in pairs(prototypes.tile) do
    local ok, layers = pcall(function()
      local m = proto.collision_mask
      return m and (m.layers or m)
    end)
    -- Shallow tiles (water-shallow, water-mud) are walkable and carry no water_tile layer: they are not
    -- shore targets. The name test is only a fallback when the mask cannot be read at all.
    local is_water
    if ok and type(layers) == "table" then is_water = layers.water_tile == true
    else is_water = name:find("water", 1, true) ~= nil end
    if is_water then names[#names + 1] = name end
  end
  table.sort(names)
  return names
end

local function tkey(x, y) return x .. ":" .. y end

local function parse_needs(v)
  if v == nil or v == "" or v == "clear" then return {kind = "clear"} end
  if v == "water_edge" then return {kind = "water_edge"} end
  if type(v) == "string" then
    local ore = v:match("^ore:(.+)$")
    if ore then return {kind = "ore", ore = ore} end
  end
  U.fail("BAD_ARGS", "needs must be water_edge | ore:<name> | clear")
end

local function entity_area(x, y, w, h, grow)
  local g = grow or 0
  return {left_top = {x = x - w / 2 - g, y = y - h / 2 - g}, right_bottom = {x = x + w / 2 + g, y = y + h / 2 + g}}
end

-- Tiles under a footprint centred at (x, y): list of tile keys' coordinates
local function footprint_tiles(x, y, w, h)
  local out = {}
  local x0, y0 = math.floor(x - w / 2 + 0.001), math.floor(y - h / 2 + 0.001)
  for tx = x0, x0 + w - 1 do
    for ty = y0, y0 + h - 1 do out[#out + 1] = {tx, ty} end
  end
  return out
end

OPS["site.find"] = function(args)
  local okp, p = pcall(U.player, args)
  p = okp and p or nil
  local surface = p and p.surface or game.get_surface("nauvis")
  if args.surface ~= nil then
    surface = game.get_surface(args.surface)
    if not surface then U.fail("BAD_ARGS", "unknown surface: " .. tostring(args.surface)) end
  end
  local force = p and p.force or game.forces["player"]
  local near = args.near ~= nil and U.pos(args.near, "near") or (p and U.rpos(p.position)) or {x = 0, y = 0}
  local radius = math.max(4, math.min(MAX_RADIUS, tonumber(args.radius) or 48))
  local needs = parse_needs(args.needs)
  local bp, rect
  if args.string ~= nil then
    bp = M.prepare(M.decode(args.string))
  elseif type(args.size) == "table" then
    local w = math.floor(tonumber(args.size.w or args.size[1]) or 0)
    local h = math.floor(tonumber(args.size.h or args.size[2]) or 0)
    if w < 1 or h < 1 or w > 64 or h > 64 then U.fail("BAD_ARGS", "size must be {w,h} within 1..64") end
    rect = {w = w, h = h}
  else
    U.fail("BAD_ARGS", "string or size{w,h} required")
  end
  local dirs = ROTATIONS
  if rect then
    dirs = {0}
  elseif args.direction ~= nil then
    dirs = {M.rotation_arg(args.direction, 0)}
  end

  local counter = {n = 0}
  local water = water_names()
  local ore_tiles
  local found, seen = {}, {}
  local truncated = false
  local spacing = bp and math.max(3, math.floor(math.max(bp.w, bp.h) / 2)) or math.max(3, math.floor(math.max(rect.w, rect.h) / 2))

  -- blueprint pivot entity for the needs
  local pivot
  if bp and needs.kind == "water_edge" then
    for _, e in ipairs(bp.ents) do if e.ptype == "offshore-pump" then pivot = e break end end
    if not pivot then U.fail("BAD_ARGS", "needs water_edge but the blueprint has no offshore-pump") end
  elseif bp and needs.kind == "ore" then
    for _, e in ipairs(bp.ents) do if e.ptype == "mining-drill" then pivot = e break end end
    if not pivot then U.fail("BAD_ARGS", "needs ore:" .. needs.ore .. " but the blueprint has no mining drill") end
  end

  local function load_ore(r)
    ore_tiles = {}
    local list = surface.find_entities_filtered{name = needs.ore, type = "resource", position = near, radius = r}
    local tiles = {}
    for _, e in ipairs(list) do
      local tx, ty = math.floor(e.position.x), math.floor(e.position.y)
      if not ore_tiles[tkey(tx, ty)] then
        ore_tiles[tkey(tx, ty)] = true
        tiles[#tiles + 1] = {x = tx, y = ty, d = U.dist({x = tx + 0.5, y = ty + 0.5}, near)}
      end
    end
    table.sort(tiles, function(a, b) return a.d < b.d end)
    return tiles
  end

  local function rect_ok(ax, ay)
    local w, h = rect.w, rect.h
    local x0, y0 = ax - math.floor(w / 2), ay - math.floor(h / 2)
    local cx, cy = x0 + w / 2, y0 + h / 2
    counter.n = counter.n + 1
    local area = entity_area(cx, cy, w, h, -0.01)
    for _, e in ipairs(surface.find_entities_filtered{area = area}) do
      if e.type ~= "resource" and e.type ~= "character" and e.type ~= "item-entity" and e.type ~= "entity-ghost" then
        return false
      end
    end
    if #surface.find_tiles_filtered{area = area, name = water, limit = 1} > 0 then return false end
    if needs.kind == "water_edge" then
      local ring = entity_area(cx, cy, w, h, 1.5)
      if #surface.find_tiles_filtered{area = ring, name = water, limit = 1} == 0 then return false end
    elseif needs.kind == "ore" then
      local n = #surface.find_entities_filtered{area = area, name = needs.ore, type = "resource"}
      if n < w * h then return false end
    end
    return true
  end

  local function extra_ok(ax, ay, d)
    if needs.kind ~= "ore" then return true end
    -- every drill stands fully on the ore
    for _, e in ipairs(bp.ents) do
      if e.ptype == "mining-drill" then
        local w = M.world_of(bp, e, ax, ay, d)
        local fw, fh = e.tw, e.th
        if swapped(w.dir) then fw, fh = fh, fw end
        for _, t in ipairs(footprint_tiles(w.x, w.y, fw, fh)) do
          if not ore_tiles[tkey(t[1], t[2])] then return false end
        end
      end
    end
    return true
  end

  -- true = stop searching
  local function try(ax, ay, d)
    local key = ax .. ":" .. ay .. ":" .. d
    if seen[key] then return false end
    seen[key] = true
    if counter.n >= CHECK_BUDGET then
      truncated = true
      return true
    end
    local ok
    if rect then
      ok = rect_ok(ax, ay)
    else
      ok = extra_ok(ax, ay, d) and M.fits(surface, force, bp, ax, ay, d, counter)
    end
    if not ok then return false end
    for _, f in ipairs(found) do
      if math.abs(f.x - ax) < spacing and math.abs(f.y - ay) < spacing then return false end
    end
    found[#found + 1] = {x = ax, y = ay, d = d}
    return #found >= WANT
  end

  local function anchor_from(e, px, py, d)
    local rx, ry = M.rot(e.x - bp.cx, e.y - bp.cy, d)
    local ax, ay = px - rx, py - ry
    if math.abs(ax - math.floor(ax + 0.5)) > 1e-6 or math.abs(ay - math.floor(ay + 0.5)) > 1e-6 then return nil end
    return math.floor(ax + 0.5), math.floor(ay + 0.5)
  end

  -- Pivot candidates (pump on a shore tile / drill on an ore tile) become anchors; the anchors are
  -- tried nearest-to-`near` first, so the first accepted ones are also the closest ones.
  local function scan(anchors)
    table.sort(anchors, function(a, b) return a.dist < b.dist end)
    for _, a in ipairs(anchors) do
      if try(a.x, a.y, a.d) then return true end
    end
    return false
  end

  local function anchor_entry(e, px, py, d)
    local ax, ay = anchor_from(e, px, py, d)
    if not ax then return nil end
    return {x = ax, y = ay, d = d, dist = U.dist({x = ax, y = ay}, near)}
  end

  local done = false
  if needs.kind == "water_edge" and bp then
    for _, r in ipairs({16, 32, 64, MAX_RADIUS}) do
      if r > radius then r = radius end
      local tiles = surface.find_tiles_filtered{name = water, position = near, radius = r, limit = 20000}
      local wset = {}
      for _, t in ipairs(tiles) do wset[tkey(t.position.x, t.position.y)] = true end
      local lands, lseen = {}, {}
      for _, t in ipairs(tiles) do
        local tx, ty = t.position.x, t.position.y
        for _, nb in ipairs({{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) do
          local lx, ly = tx + nb[1], ty + nb[2]
          local k = tkey(lx, ly)
          if not wset[k] and not lseen[k] then
            lseen[k] = true
            lands[#lands + 1] = {x = lx, y = ly, d = U.dist({x = lx + 0.5, y = ly + 0.5}, near)}
          end
        end
      end
      table.sort(lands, function(a, b) return a.d < b.d end)
      local anchors = {}
      for i = 1, math.min(#lands, 800) do
        local l = lands[i]
        for _, d in ipairs(dirs) do
          local pd = (pivot.dir + d) % 16
          local pos = U.snap({x = l.x + 0.5, y = l.y + 0.5}, pivot.tw, pivot.th, pd)
          local a = anchor_entry(pivot, pos.x, pos.y, d)
          if a then anchors[#anchors + 1] = a end
        end
      end
      done = scan(anchors)
      if done or r >= radius then break end
    end
  elseif needs.kind == "ore" and bp then
    local tiles = load_ore(radius + 8)
    local anchors = {}
    for i = 1, math.min(#tiles, 1500) do
      local t = tiles[i]
      for _, d in ipairs(dirs) do
        local pd = (pivot.dir + d) % 16
        local fw, fh = pivot.tw, pivot.th
        if swapped(pd) then fw, fh = fh, fw end
        -- the pivot drill's footprint has this ore tile as its top-left tile
        local a = anchor_entry(pivot, t.x + fw / 2, t.y + fh / 2, d)
        if a and a.dist <= radius then anchors[#anchors + 1] = a end
      end
    end
    done = scan(anchors)
  else
    if needs.kind == "ore" then ore_tiles = {} end
    -- clear (and size mode): integer anchors, nearest to `near` first
    local nx, ny = math.floor(near.x + 0.5), math.floor(near.y + 0.5)
    local offs = {}
    local r2 = radius * radius
    for dx = -radius, radius do
      for dy = -radius, radius do
        local q = dx * dx + dy * dy
        if q <= r2 then offs[#offs + 1] = {dx, dy, q} end
      end
    end
    table.sort(offs, function(a, b) return a[3] < b[3] end)
    for _, o in ipairs(offs) do
      for _, d in ipairs(dirs) do
        if try(nx + o[1], ny + o[2], d) then done = true break end
      end
      if done then break end
    end
  end

  table.sort(found, function(a, b)
    return U.dist({x = a.x, y = a.y}, near) < U.dist({x = b.x, y = b.y}, near)
  end)
  local cands = {}
  for i, f in ipairs(found) do
    cands[i] = {position = {x = f.x, y = f.y}, direction = f.d,
                distance = U.round(U.dist({x = f.x, y = f.y}, near), 1)}
  end
  local out = {candidates = cands, checked = counter.n, truncated = truncated, needs = args.needs or "clear",
               near = near, radius = radius}
  if bp then
    out.entities = bp.n
    out.bbox = {w = bp.w, h = bp.h}
    out.anchor = "bounding-box centre, rounded"
  else
    out.bbox = {w = rect.w, h = rect.h}
    out.anchor = "rectangle left-top + floor(size/2)"
  end
  if #cands == 0 then
    out.note = truncated and "search budget exhausted; try a smaller radius or a different near"
      or "no free site found within the radius"
  end
  return out
end

return M
