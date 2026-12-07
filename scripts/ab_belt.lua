-- Belt path planner (0.6.0, used by macro.belt). Pure geometry + callbacks: nothing here builds
-- or touches items; ab_macro does the building tile by tile through ab_build.
--
-- Tiles are integer pairs (tx, ty); the tile centre is (tx + 0.5, ty + 0.5). Directions are
-- indices 1..4 = north, east, south, west (Factorio 16-way value = (index - 1) * 4).
--
-- A* over tiles (4-neighbour). State = (tile, arrival direction, "came out of an underground").
--   * a normal step costs 1 (+0.15 for a turn, + the caller's penalty for the tile);
--   * an underground pair costs its length + UG_PENALTY: entrance on the current tile (it must
--     be entered straight, or be the start), exit 2..max_ug tiles ahead on a free tile; the
--     exit continues straight (its output goes to exit + direction), so the next step is forced;
--   * the goal is the `to` tile, or (join mode) a free tile next to an existing belt, entered
--     from the side or from behind but never head-on.
local P = {}

P.DX = {0, 1, 0, -1}
P.DY = {-1, 0, 1, 0}
P.UG_PENALTY = 8
P.TURN_COST = 0.15
P.BEHIND_JOIN_COST = 2     -- joining a belt from behind turns a curve into a straight piece
P.MAX_EXPANSIONS = 40000
P.PAD = 25                 -- search window around the two endpoints

local function opposite(k) return (k + 1) % 4 + 1 end
P.opposite = opposite

function P.dir16(k) return (k - 1) * 4 end

-- direction index of a 16-way value (0,4,8,12); nil for the diagonals
function P.index_of(dir16)
  if type(dir16) ~= "number" or dir16 % 4 ~= 0 then return nil end
  return (dir16 / 4) % 4 + 1
end

---------------------------------------------------------------- binary heap (min on f)

local function heap_push(h, item)
  local n = #h + 1
  h[n] = item
  while n > 1 do
    local parent = math.floor(n / 2)
    if h[parent].f <= h[n].f then break end
    h[parent], h[n] = h[n], h[parent]
    n = parent
  end
end

local function heap_pop(h)
  local n = #h
  if n == 0 then return nil end
  local top = h[1]
  h[1] = h[n]
  h[n] = nil
  n = n - 1
  local i = 1
  while true do
    local l, r, s = i * 2, i * 2 + 1, i
    if l <= n and h[l].f < h[s].f then s = l end
    if r <= n and h[r].f < h[s].f then s = r end
    if s == i then break end
    h[s], h[i] = h[i], h[s]
    i = s
  end
  return top
end

---------------------------------------------------------------- planner

-- opts:
--   from {tx,ty}, to {tx,ty}                  endpoints (the start tile is not tested with free())
--   free(tx,ty) -> bool                       a belt can be built on this tile
--   penalty(tx,ty) -> number? (>= 0)          soft cost of using a tile
--   join {dir = k}?                           `to` holds an existing belt flowing in direction k
--   max_ug (0 = no undergrounds), ug_axis(tx,ty) -> "h"|"v"|nil  an existing underground there
--   start_fixed                               the start tile already holds a built belt (no entrance there)
--   max_len, default_dir (index, used for a one-tile path), budget
-- Returns {ok=true, nodes={{tx,ty,kind="belt|entrance|exit",dir=k}...}, len, pairs, expansions}
--      or {ok=false, reason="NO_PATH|TOO_LONG|BUDGET", expansions}
function P.plan(o)
  local free, penalty = o.free, o.penalty or function() return 0 end
  local max_ug = o.max_ug or 0
  local max_len = o.max_len or 200
  local budget = o.budget or P.MAX_EXPANSIONS
  local fx, fy, tx0, ty0 = o.from.tx, o.from.ty, o.to.tx, o.to.ty
  local minx, maxx = math.min(fx, tx0) - P.PAD, math.max(fx, tx0) + P.PAD
  local miny, maxy = math.min(fy, ty0) - P.PAD, math.max(fy, ty0) + P.PAD

  -- goal tiles and the direction of the last belt
  local goal = {}
  local function gkey(x, y) return x .. "," .. y end
  if o.join then
    for k = 1, 4 do
      -- tile T = to - v(k) enters `to` moving in direction k; head-on (k opposite the belt) is refused
      if k ~= opposite(o.join.dir) then
        local gx, gy = tx0 - P.DX[k], ty0 - P.DY[k]
        if (gx == fx and gy == fy) or free(gx, gy) then
          goal[gkey(gx, gy)] = {last = k, extra = (k == o.join.dir) and P.BEHIND_JOIN_COST or 0}
        end
      end
    end
  else
    goal[gkey(tx0, ty0)] = {last = nil, extra = 0}
  end
  if next(goal) == nil then return {ok = false, reason = "NO_PATH", expansions = 0} end

  local goal_list = {}
  for key in pairs(goal) do
    local gx, gy = key:match("^(-?%d+),(-?%d+)$")
    goal_list[#goal_list + 1] = {tonumber(gx), tonumber(gy)}
  end
  local function h(x, y)
    local m = math.huge
    for _, g in ipairs(goal_list) do
      local d = math.abs(x - g[1]) + math.abs(y - g[2])
      if d < m then m = d end
    end
    return m
  end

  local nodes, open = {}, {}
  local function skey(x, y, din, ex) return x .. "," .. y .. "," .. din .. "," .. ex end
  local start = {tx = fx, ty = fy, din = 0, ex = 0, g = 0, len = 1, key = skey(fx, fy, 0, 0)}
  nodes[start.key] = start
  heap_push(open, {f = h(fx, fy), node = start})
  local closed = {}
  local expansions = 0
  local too_long = false
  local best      -- {node, last, total}: cheapest goal reached so far

  local function relax(from_node, nx, ny, k, ex, step_cost, add_len, jump)
    local len = from_node.len + add_len
    if len > max_len then too_long = true return end
    local key = skey(nx, ny, k, ex)
    local g = from_node.g + step_cost
    local old = nodes[key]
    if old and old.g <= g then return end
    local n = {tx = nx, ty = ny, din = k, ex = ex, g = g, len = len, parent = from_node, jump = jump, key = key}
    nodes[key] = n
    heap_push(open, {f = g + h(nx, ny), node = n})
  end

  while true do
    local top = heap_pop(open)
    if not top then break end
    if best and top.f >= best.total then break end
    local cur = top.node
    if nodes[cur.key] == cur and not closed[cur.key] then
      closed[cur.key] = true
      expansions = expansions + 1
      if expansions > budget then return {ok = false, reason = "BUDGET", expansions = expansions} end
      local gk = goal[gkey(cur.tx, cur.ty)]
      if gk then
        local at_goal = true
        if o.join then
          -- the last belt faces `to`; an underground exit only flows straight
          at_goal = not (cur.ex == 1 and cur.din ~= gk.last) and not (cur.din ~= 0 and cur.din == opposite(gk.last))
        end
        if at_goal then
          local total = cur.g + gk.extra
          if not best or total < best.total then best = {node = cur, last = gk.last, total = total} end
        end
      end
      for k = 1, 4 do
        local allowed = true
        if cur.din ~= 0 and k == opposite(cur.din) then allowed = false end
        if cur.ex == 1 and k ~= cur.din then allowed = false end
        if allowed then
          local nx, ny = cur.tx + P.DX[k], cur.ty + P.DY[k]
          if nx >= minx and nx <= maxx and ny >= miny and ny <= maxy and free(nx, ny) then
            local turn = (cur.din ~= 0 and k ~= cur.din) and P.TURN_COST or 0
            relax(cur, nx, ny, k, 0, 1 + turn + (penalty(nx, ny) or 0), 1, false)
          end
        end
        -- underground pair: entrance on the current tile, entered straight (or the start tile)
        if allowed and max_ug >= 2 and cur.ex == 0 and (cur.din == k or (cur.din == 0 and not o.start_fixed)) then
          local axis = (k == 1 or k == 3) and "v" or "h"
          for j = 2, max_ug do
            -- tiles under the pair must not hold another underground of the same axis (it would pair with it)
            local mx, my = cur.tx + P.DX[k] * (j - 1), cur.ty + P.DY[k] * (j - 1)
            if o.ug_axis and o.ug_axis(mx, my) == axis then break end
            local ex_, ey_ = cur.tx + P.DX[k] * j, cur.ty + P.DY[k] * j
            if ex_ >= minx and ex_ <= maxx and ey_ >= miny and ey_ <= maxy and free(ex_, ey_)
                and not (o.ug_axis and o.ug_axis(ex_, ey_) == axis) then
              relax(cur, ex_, ey_, k, 1, j + P.UG_PENALTY + (penalty(ex_, ey_) or 0), j, true)
            end
          end
        end
      end
    end
  end

  if not best then
    return {ok = false, reason = too_long and "TOO_LONG" or "NO_PATH", expansions = expansions}
  end
  local found = best

  -- rebuild the tile list
  local rev = {}
  local n = found.node
  while n do
    rev[#rev + 1] = n
    n = n.parent
  end
  local out, pairs_n, len = {}, 0, 0
  for i = #rev, 1, -1 do
    local nd = rev[i]
    local nxt = rev[i - 1]
    local rec = {tx = nd.tx, ty = nd.ty, kind = "belt"}
    if nd.jump then rec.kind = "exit" end
    if nxt then
      rec.dir = nxt.din
      if nxt.jump then
        rec.kind = "entrance"
        pairs_n = pairs_n + 1
      end
      len = len + (nxt.jump and (math.abs(nxt.tx - nd.tx) + math.abs(nxt.ty - nd.ty)) or 1)
    else
      rec.dir = found.last or (nd.din ~= 0 and nd.din) or o.default_dir or 2
    end
    out[#out + 1] = rec
  end
  -- an entrance carries its own direction, an exit the direction it was entered with
  for _, rec in ipairs(out) do
    if rec.kind == "exit" and rec.dir == nil then rec.dir = 2 end
  end
  return {ok = true, nodes = out, len = len + 1, pairs = pairs_n, expansions = expansions}
end

return P
