-- Small helpers shared by ops and jobs.
local M = {}

-- Raise a structured error; caught by the command handler's pcall.
function M.fail(code, msg)
  error({ab_err = true, code = code, msg = msg}, 0)
end

-- Accept {x=,y=} or {x,y} (JSON arrays decode to 1-indexed tables).
function M.pos(v, what)
  if type(v) ~= "table" then M.fail("BAD_ARGS", (what or "position") .. " must be {x,y}") end
  local x = v.x or v[1]
  local y = v.y or v[2]
  if type(x) ~= "number" or type(y) ~= "number" then
    M.fail("BAD_ARGS", (what or "position") .. " must have numeric x,y")
  end
  return {x = x, y = y}
end

-- Accept {{x1,y1},{x2,y2}} or {left_top=..., right_bottom=...}; returns normalised box.
function M.area(v)
  if type(v) ~= "table" then M.fail("BAD_ARGS", "area must be [[x1,y1],[x2,y2]]") end
  local a = M.pos(v.left_top or v[1], "area.left_top")
  local b = M.pos(v.right_bottom or v[2], "area.right_bottom")
  local lt = {x = math.min(a.x, b.x), y = math.min(a.y, b.y)}
  local rb = {x = math.max(a.x, b.x), y = math.max(a.y, b.y)}
  return {left_top = lt, right_bottom = rb}
end

function M.dist(a, b)
  local dx, dy = a.x - b.x, a.y - b.y
  return math.sqrt(dx * dx + dy * dy)
end

function M.round(v, digits)
  local m = 10 ^ (digits or 2)
  return math.floor(v * m + 0.5) / m
end

function M.rpos(p)
  return {x = M.round(p.x, 2), y = M.round(p.y, 2)}
end

-- Snap a requested position to where an entity of tile size w x h can stand:
-- odd size -> centre of a tile (n + 0.5), even size -> tile border (integer).
-- East/west rotation swaps width and height.
function M.snap(pos, w, h, dir)
  w, h = w or 1, h or 1
  if dir == defines.direction.east or dir == defines.direction.west then w, h = h, w end
  local function axis(v, n)
    if n % 2 == 0 then return math.floor(v + 0.5) end
    return math.floor(v) + 0.5
  end
  return {x = axis(pos.x, w), y = axis(pos.y, h)}
end

-- Direction from a name ("north", "east", ...) or number; nil -> default.
function M.direction(v, default)
  if v == nil then return default end
  if type(v) == "number" then return math.floor(v) end
  if type(v) == "string" and defines.direction[v] ~= nil then return defines.direction[v] end
  M.fail("BAD_ARGS", "unknown direction: " .. tostring(v))
end

-- 8-way walking direction toward (dx,dy). Factorio y grows to the south.
-- Uses slope thresholds (tan 67.5 deg ~ 2.414) instead of trig.
function M.dir8(dx, dy)
  local ax, ay = math.abs(dx), math.abs(dy)
  local d = defines.direction
  if ax > 2.414 * ay then
    return dx > 0 and d.east or d.west
  elseif ay > 2.414 * ax then
    return dy > 0 and d.south or d.north
  elseif dx > 0 then
    return dy > 0 and d.southeast or d.northeast
  else
    return dy > 0 and d.southwest or d.northwest
  end
end

-- Resolve the acting player: args.player (index or name) or the first connected player with a character.
function M.player(args)
  local p
  if args and args.player ~= nil then
    p = game.get_player(args.player)
    if not (p and p.valid) then M.fail("NO_PLAYER", "player not found: " .. tostring(args.player)) end
    return p
  end
  for _, cp in pairs(game.connected_players) do
    if cp.character then return cp end
  end
  M.fail("NO_PLAYER", "no connected player with a character")
end

function M.controller_name(v)
  for name, val in pairs(defines.controllers) do
    if val == v then return name end
  end
  return tostring(v)
end

-- Top-N items of an inventory by count: {{name=,q=,n=}, ...}
function M.inv_top(inv, n)
  if not inv then return {} end
  local items = inv.get_contents()
  table.sort(items, function(a, b)
    if a.count ~= b.count then return a.count > b.count end
    return a.name < b.name
  end)
  local out = {}
  for i = 1, math.min(n, #items) do
    local it = items[i]
    out[i] = {name = it.name, q = it.quality, n = it.count}
  end
  return out
end

return M
