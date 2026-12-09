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

-- 0.9.0: agents play while their human is offline (owner 2026-12-09: «игра для агентов»).
-- A disconnected player keeps a character in the world, but LuaPlayer.character is nil then; the
-- character is reachable through get_associated_characters(). M.actor wraps it in a stand-in that
-- reads like a LuaPlayer: player-only fields come from the player, everything else from the
-- character (LuaControl). Building has no LuaPlayer, so it places the entity for the force and
-- spends the real item from the character's hand: nothing is created from air.
local PLAYER_ONLY = {index = true, name = true, connected = true, cheat_mode = true, gui = true,
  get_alerts = true, display_scale = true, display_resolution = true, admin = true, color = true,
  get_associated_characters = true}

-- 0.9.1: Factorio keeps a disconnected player's character in the world but exposes no link to it
-- (LuaPlayer.character is nil, get_associated_characters() is empty — live 2026-12-09). The mod
-- remembers it when the player leaves (M.remember_leaving); a character left before 0.9.1 is matched
-- when exactly one offline player and exactly one unclaimed character exist.
local function offline_map()
  storage.ab_offline_chars = storage.ab_offline_chars or {}
  return storage.ab_offline_chars
end

-- 0.9.2: Factorio logs a leaving player's character off with him (it leaves the world until he is back;
-- live 2026-12-09: none found within 320 tiles). Just before he leaves, switch him to the spectator
-- controller: the character stays standing in the world, unattached, and agents drive it. Spectator,
-- not ghost: a ghost in multiplayer respawns and would get a second character.
function M.remember_leaving(p)
  if not (p and p.valid and p.character and p.character.valid) then return end
  local ch = p.character
  offline_map()[p.index] = ch
  pcall(function() p.set_controller{type = defines.controllers.spectator} end)
end

-- Back in the game: put the player into his character again (wherever the agents walked it).
function M.forget_leaving(p)
  if not (p and p.valid) then return end
  local map = offline_map()
  local ch = map[p.index]
  map[p.index] = nil
  if p.controller_type ~= defines.controllers.spectator then return end
  if ch and ch.valid and not ch.player then
    pcall(function() p.set_controller{type = defines.controllers.character, character = ch} end)
  else  -- the character died while he was away: respawn as the game does after a death
    pcall(function() p.set_controller{type = defines.controllers.ghost} end)
    pcall(function() p.ticks_to_respawn = 300 end)
  end
end

local function known(c)
  for _, v in pairs(offline_map()) do if v == c then return true end end
  return false
end

function M.offline_character(p)
  if not (p and p.valid) or p.connected then return nil end
  local map = offline_map()
  local c = map[p.index]
  if c and c.valid and not c.player then return c end
  map[p.index] = nil
  local ok, list = pcall(function() return p.get_associated_characters() end)
  if ok and list then
    for _, ac in pairs(list) do if ac.valid then return ac end end
  end
  local unmapped = 0
  for _, op in pairs(game.players) do
    if not op.connected and not (map[op.index] and map[op.index].valid) then unmapped = unmapped + 1 end
  end
  if unmapped ~= 1 then return nil end
  local free
  for _, surf in pairs(game.surfaces) do
    for _, ch in pairs(surf.find_entities_filtered{type = "character"}) do
      if ch.valid and not ch.player and not known(ch) then
        if free then return nil end  -- more than one: not ours to guess
        free = ch
      end
    end
  end
  if free then map[p.index] = free end
  return free
end

local function offline_place(a, params)
  local ch = a.character
  local cur = ch.cursor_stack
  if not (cur and cur.valid_for_read) then return nil, "empty hand" end
  local pr = cur.prototype.place_result
  if not pr then return nil, cur.name .. " cannot be placed" end
  local spec = {name = pr.name, position = params.position, direction = params.direction or defines.direction.north,
                force = ch.force, build_check_type = defines.build_check_type.manual}
  if not ch.surface.can_place_entity(spec) then return nil, "can_place_entity=false" end
  return pr, cur
end

local function offline_build(a, params)
  local pr, cur = offline_place(a, params)
  if not pr then error("cannot build: " .. tostring(cur)) end
  local ch = a.character
  local e = ch.surface.create_entity{name = pr.name, position = params.position,
    direction = params.direction or defines.direction.north, force = ch.force, quality = cur.quality,
    player = a.player, raise_built = true}
  if not e then error("create_entity returned nil") end
  if cur.count <= 1 then cur.clear() else cur.count = cur.count - 1 end  -- the real item is spent
  return e
end

function M.actor(p)
  if not (p and p.valid) then return nil end
  if p.connected then return p.character and p or nil end
  local ch = M.offline_character(p)
  if not ch then return nil end
  local a = {offline = true, player = p, character = ch, controller_type = defines.controllers.character}
  a.can_build_from_cursor = function(params) return offline_place(a, params) ~= nil end
  a.build_from_cursor = function(params) return offline_build(a, params) end
  a.set_controller = function() M.fail("PLAYER_OFFLINE", "the player is offline") end
  -- 0.9.3: clear_cursor is LuaPlayer-only (live: "LuaEntity doesn't contain key clear_cursor" left a drill
  -- in the offline hand); put the hand back into the main inventory as the player's clear_cursor does
  a.clear_cursor = function()
    local cur = ch.cursor_stack
    if not (cur and cur.valid_for_read) then return true end
    local inv = ch.get_main_inventory()
    local moved = inv and inv.insert(cur) or 0
    if moved >= cur.count then cur.clear() else cur.count = cur.count - moved end
    return not cur.valid_for_read
  end
  return setmetatable(a, {
    __index = function(_, k)
      if PLAYER_ONLY[k] then return p[k] end
      return ch[k]
    end,
    __newindex = function(_, k, v) ch[k] = v end,
  })
end

-- Resolve the acting player: args.player (index or name) or the first player with a character.
-- Returns a LuaPlayer (connected) or the offline stand-in above.
function M.player(args)
  if args and args.player ~= nil then
    local p = game.get_player(args.player)
    if not (p and p.valid) then M.fail("NO_PLAYER", "player not found: " .. tostring(args.player)) end
    return M.actor(p) or p
  end
  for _, cp in pairs(game.connected_players) do
    if cp.character then return cp end
  end
  for _, op in pairs(game.players) do
    local a = M.actor(op)
    if a then return a end
  end
  M.fail("NO_PLAYER", "no player with a character")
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
