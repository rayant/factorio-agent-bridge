-- "Unconnected" analysis for base.summary (0.6.0). Read-only.
-- A production machine (assembling machine, lab, furnace, chemical plant) is CONNECTED when at least one of
--   * an inserter drops into it and that inserter's pickup source is supplied:
--       - a belt that a belt chain / inserter / mining drill feeds,
--       - a chest that some inserter drops into,
--       - another machine that is itself connected;
--   * a mining drill drops straight into it.
-- Otherwise it is listed with a Russian reason. A chest that only the CHARACTER filled (ab_transfer records
-- storage.ab.hand_fed) and that no inserter feeds is "ручная подача" (manual = true).
-- Heuristic: it does not know items, recipes or throughput, only whether a supply chain exists.
local U = require("scripts.ab_util")

local C = {}

local MACHINE_TYPES = {["assembling-machine"] = true, lab = true, furnace = true, ["chemical-plant"] = true}
local BELT_TYPES = {["transport-belt"] = true, ["underground-belt"] = true, splitter = true, loader = true,
                    ["loader-1x1"] = true, ["linked-belt"] = true}
local CHEST_TYPES = {container = true, ["logistic-container"] = true}
local MAX_MACHINES = 400
local MAX_BELTS = 800        -- belts visited in one summary; beyond it a source counts as supplied (unknown)
local MAX_DEPTH = 6

local function get(e, field)
  local ok, v = pcall(function() return e[field] end)
  if ok then return v end
  return nil
end

local function key(e)
  return string.format("%s@%.1f:%.1f", e.name, e.position.x, e.position.y)
end

local function box_area(e, pad)
  local x, y = e.position.x, e.position.y
  local ok, bb = pcall(function() return e.bounding_box end)
  local x1, y1, x2, y2 = x - 0.5, y - 0.5, x + 0.5, y + 0.5
  if ok and bb then
    local lt, rb = bb.left_top or bb[1], bb.right_bottom or bb[2]
    x1, y1, x2, y2 = lt.x or lt[1], lt.y or lt[2], rb.x or rb[1], rb.y or rb[2]
  elseif e.half then
    x1, y1, x2, y2 = x - e.half, y - e.half, x + e.half, y + e.half
  end
  return {{x1 - pad, y1 - pad}, {x2 + pad, y2 + pad}}
end

-- inserters / drills whose drop target is `target` (searched in a ring around it)
local function droppers(surf, target, types)
  local out = {}
  local ok, list = pcall(function()
    return surf.find_entities_filtered{area = box_area(target, 1.6), type = types}
  end)
  if not ok then return out end
  for _, e in ipairs(list) do
    if e.valid and get(e, "drop_target") == target then out[#out + 1] = e end
  end
  return out
end

function C.analyze(surf, force, found, hand_fed)
  hand_fed = hand_fed or {}
  local belt_memo, machine_memo = {}, {}
  local belts_visited = 0

  local function belt_fed(start)
    local k = key(start)
    if belt_memo[k] ~= nil then return belt_memo[k] end
    local seen, queue, head = {[k] = true}, {start}, 1
    local fed = false
    while head <= #queue and not fed do
      local b = queue[head]
      head = head + 1
      belts_visited = belts_visited + 1
      if belts_visited > MAX_BELTS then fed = true break end   -- unknown: do not accuse
      if #droppers(surf, b, {"inserter", "mining-drill"}) > 0 then
        fed = true
      else
        local nb = get(b, "belt_neighbours")
        local ups = {}
        if type(nb) == "table" and nb.inputs then
          for _, u in ipairs(nb.inputs) do ups[#ups + 1] = u end
        end
        if get(b, "type") == "underground-belt" and get(b, "belt_to_ground_type") == "output" then
          local ug = get(b, "underground_belt_neighbour")
          if ug then ups[#ups + 1] = ug end
        end
        for _, u in ipairs(ups) do
          if u.valid then
            local uk = key(u)
            if not seen[uk] then
              seen[uk] = true
              queue[#queue + 1] = u
            end
          end
        end
      end
    end
    belt_memo[k] = fed
    return fed
  end

  local machine_status

  -- "ok" | "manual" | "empty" (source cannot supply anything)
  local function source_status(s, depth)
    if not (s and s.valid) then return "empty" end
    local t = s.type
    if BELT_TYPES[t] then return belt_fed(s) and "ok" or "empty" end
    if CHEST_TYPES[t] then
      if #droppers(surf, s, {"inserter", "mining-drill"}) > 0 then return "ok" end
      if s.unit_number and hand_fed[s.unit_number] then return "manual" end
      return "empty"
    end
    if MACHINE_TYPES[t] then
      if depth >= MAX_DEPTH then return "ok" end
      local st = machine_status(s, depth + 1)
      return st == "ok" and "ok" or "empty"
    end
    return "ok"   -- anything else (pumps, wagons...): not our business, do not accuse
  end

  -- "ok" | "none" (nothing drops into it) | "manual" | "empty"
  machine_status = function(m, depth)
    local k = key(m)
    if machine_memo[k] ~= nil then return machine_memo[k] end
    machine_memo[k] = "ok"          -- break cycles optimistically
    local res
    local feeders = droppers(surf, m, {"inserter"})
    local drills = droppers(surf, m, {"mining-drill"})
    if #drills > 0 then
      res = "ok"
    elseif #feeders == 0 then
      res = (m.unit_number and hand_fed[m.unit_number]) and "manual" or "none"
    else
      local worst = "empty"
      res = nil
      for _, ins in ipairs(feeders) do
        local st = source_status(get(ins, "pickup_target"), depth)
        if st == "ok" then res = "ok" break end
        if st == "manual" then worst = "manual" end
      end
      res = res or worst
    end
    machine_memo[k] = res
    return res
  end

  local REASON = {
    none = "ничего не подаёт на вход (нет манипулятора и бура)",
    empty = "вход идёт с ленты/ящика, который никто не наполняет",
    manual = "ручная подача: в ящик на входе кладёт только персонаж",
  }

  local out, total, n = {}, 0, 0
  for _, e in ipairs(found) do
    if e.valid and MACHINE_TYPES[e.type] then
      n = n + 1
      if n > MAX_MACHINES then break end
      local has_recipe = true
      if e.type == "assembling-machine" or e.type == "chemical-plant" or e.type == "furnace" then
        local okr, r = pcall(function() return e.get_recipe() end)
        if e.type ~= "furnace" and okr and r == nil then has_recipe = false end
      end
      if has_recipe then
        local st = machine_status(e, 0)
        if st ~= "ok" then
          total = total + 1
          if #out < 20 then
            out[#out + 1] = {name = e.name, position = U.rpos(e.position), reason = REASON[st],
                             manual = (st == "manual") or nil}
          end
        end
      end
    end
  end
  return out, total
end

return C
