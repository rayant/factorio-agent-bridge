-- Vision ops (mod 0.8.1): "view.screenshot" and "view.coords". Both are READS and both run
-- through our own /ab command, so the anti-cheat never flags them (it exempts "ab").
-- view.screenshot only calls LuaGameScript.take_screenshot (renders a file; touches no game state).
-- view.coords is a bounded find_entities_filtered over an area / circle.
local U = require("scripts.ab_util")

local M = {}

local ZOOM_MIN, ZOOM_MAX, ZOOM_DEFAULT = 0.05, 2, 0.3
local RES_MAX_X, RES_MAX_Y = 3840, 2160
local RES_MIN = 16
local RES_DEFAULT = {x = 1920, y = 1080}
local NAME_MAX = 40
local SHOT_DIR = "agent-bridge/shots/"
local COORDS_MAX = 500
local COORDS_RADIUS_MAX = 256
local COORDS_RADIUS_DEFAULT = 32

-- [a-z0-9_-], max 40 chars; anything else becomes "_"; nothing left -> "shot".
function M.sanitise_name(v)
  local s = tostring(v or ""):lower():gsub("[^a-z0-9_%-]", "_")
  s = s:sub(1, NAME_MAX)
  if s == "" then s = "shot" end
  return s
end

local function resolution(v)
  if v == nil then return {x = RES_DEFAULT.x, y = RES_DEFAULT.y} end
  if type(v) ~= "table" then U.fail("BAD_ARGS", "resolution must be {x,y}") end
  local x = v.x or v[1]
  local y = v.y or v[2]
  if type(x) ~= "number" or type(y) ~= "number" or x ~= math.floor(x) or y ~= math.floor(y) then
    U.fail("BAD_ARGS", "resolution must be integers {x,y}")
  end
  if x < RES_MIN or y < RES_MIN or x > RES_MAX_X or y > RES_MAX_Y then
    U.fail("BAD_ARGS", "resolution must be " .. RES_MIN .. ".." .. RES_MAX_X .. " x " .. RES_MIN .. ".." .. RES_MAX_Y)
  end
  return {x = x, y = y}
end

local function surface_of(args)
  local s = game.get_surface(args.surface or "nauvis")
  if not s then U.fail("BAD_ARGS", "unknown surface: " .. tostring(args.surface)) end
  return s
end

M.OPS = {}

M.OPS["view.screenshot"] = function(args)
  local pos = U.pos(args.position)
  local zoom = ZOOM_DEFAULT
  if args.zoom ~= nil then
    zoom = args.zoom
    if type(zoom) ~= "number" or zoom < ZOOM_MIN or zoom > ZOOM_MAX then
      U.fail("BAD_ARGS", "zoom must be a number " .. ZOOM_MIN .. ".." .. ZOOM_MAX)
    end
  end
  local res = resolution(args.resolution)
  local surface = surface_of(args)
  local info = true
  if args.show_entity_info ~= nil then
    if type(args.show_entity_info) ~= "boolean" then U.fail("BAD_ARGS", "show_entity_info must be boolean") end
    info = args.show_entity_info
  end
  local daytime = 0
  if args.daytime ~= nil then
    daytime = args.daytime
    if type(daytime) ~= "number" or daytime < 0 or daytime > 1 then U.fail("BAD_ARGS", "daytime must be 0..1") end
  end
  if args.name ~= nil and type(args.name) ~= "string" then U.fail("BAD_ARGS", "name must be a string") end
  local tick = game.tick
  local rel = SHOT_DIR .. tick .. "-" .. M.sanitise_name(args.name) .. ".png"
  game.take_screenshot{
    surface = surface, position = pos, zoom = zoom, resolution = res,
    show_entity_info = info, daytime = daytime, path = rel,
    show_gui = false, anti_alias = false,
  }
  return {path = rel, tick = tick, position = pos, zoom = zoom, resolution = res, surface = surface.name}
end

local function str_list(v, what)
  if v == nil then return nil end
  if type(v) == "string" then return {v} end
  if type(v) ~= "table" then U.fail("BAD_ARGS", what .. " must be a string or an array of strings") end
  local out = {}
  for _, x in ipairs(v) do
    if type(x) ~= "string" then U.fail("BAD_ARGS", what .. " must contain strings only") end
    out[#out + 1] = x
  end
  if #out == 0 then return nil end
  return out
end

M.OPS["view.coords"] = function(args)
  local surface = surface_of(args)
  local f = args.filter
  if f ~= nil and type(f) ~= "table" then U.fail("BAD_ARGS", "filter must be an object") end
  f = f or {}
  local force = f.force or "player"
  if force ~= "player" and force ~= "enemy" and force ~= "all" then
    U.fail("BAD_ARGS", "filter.force must be player|enemy|all")
  end
  local q = {}
  local shape
  if args.area ~= nil then
    local area = U.area(args.area)
    local lim = COORDS_RADIUS_MAX * 2
    if area.right_bottom.x - area.left_top.x > lim or area.right_bottom.y - area.left_top.y > lim then
      U.fail("AREA_TOO_LARGE", "area must be at most " .. lim .. "x" .. lim)
    end
    q.area = area
    shape = {area = area}
  elseif args.position ~= nil then
    local pos = U.pos(args.position)
    local r = args.radius
    if r == nil then r = COORDS_RADIUS_DEFAULT end
    if type(r) ~= "number" or r <= 0 or r > COORDS_RADIUS_MAX then
      U.fail("BAD_ARGS", "radius must be a number in (0, " .. COORDS_RADIUS_MAX .. "]")
    end
    q.position = pos
    q.radius = r
    shape = {position = pos, radius = r}
  else
    U.fail("BAD_ARGS", "area or position+radius required")
  end
  if force ~= "all" then q.force = force end
  q.type = str_list(f.types, "filter.types")
  q.name = str_list(f.names, "filter.names")
  q.limit = COORDS_MAX + 1
  local found = surface.find_entities_filtered(q)
  local out = {}
  for i, e in ipairs(found) do
    if i > COORDS_MAX then break end
    out[#out + 1] = {n = e.name, t = e.type, p = U.rpos(e.position), f = e.force and e.force.name or nil}
  end
  return {surface = surface.name, force = force, area = shape.area, position = shape.position, radius = shape.radius,
          count = #out, truncated = #found > COORDS_MAX, max = COORDS_MAX, entities = out}
end

return M
