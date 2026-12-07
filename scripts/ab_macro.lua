-- Macro ops (0.4.0): long, tick-driven jobs that chain the existing single-step machinery
-- (pathfinding walk, character mining, hand crafting, building from the cursor, the audited
-- transfer helper) so one agent call does what used to take dozens.
--
--   macro.gather{item, count, near?}            mine ore/stone/coal/wood until +count is held
--   macro.craft{recipe, count}                   craft, hand-crafting intermediates first
--   macro.place{name, position, direction?, fuel?, input?}
--   macro.place_blueprint{string, position, direction?, fuel?{item, per_entity}, set_recipes?}   (0.5.0)
--   macro.drill_line{resource, count, output, fuel{item, per_entity}, near?}
--   macro.service{area|positions, fuel?, collect?, refill_input?, ammo?{item, per_turret}}   (ammo: 0.7.0)
--   macro.belt{from, to, item?, avoid_radius?, max_len?}   lay a belt path tile by tile (0.6.0)
--   macro.inserter_link{from_entity, to, mode?}   inserter (+ pole) between a machine/chest and a belt tile (0.6.0)
--   base.summary{radius?, position?, fuel_low?, ammo_low?, types?}  (read-only, synchronous; 0.6.0: + unconnected[]; 0.7.0: + ammo_low[])
--
-- A macro is a job of kind "macro.*" (ab_jobs). It owns at most one child job (walk / mine /
-- craft) at a time; on_tick runs the macro's handler only when no child is active, with the
-- finished child as input. Every macro keeps `steps` (short Russian lines), `result` and ends
-- with `summary_ru`. Final states: done | failed | stuck (TIMEOUT / repeated stalls) | cancelled.
-- Rules kept: no create_entity, no teleport, no item spawning; items move only through
-- scripts.ab_transfer (and building goes inventory -> cursor -> world in scripts.ab_build).
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")
local jobs = require("scripts.ab_jobs")
local E = require("scripts.ab_entity")
local B = require("scripts.ab_build")
local transfer = require("scripts.ab_transfer")
local BP = require("scripts.ab_blueprint")
local BELT = require("scripts.ab_belt")
local CONNECT = require("scripts.ab_connect")

local M = {OPS = {}}
local OPS = M.OPS
local ACTIVE = jobs.ACTIVE

local MAX_FAILS = 5              -- unreachable/stalled targets or spots before the macro gives up
local MAX_STEPS = 40             -- step log length (oldest dropped)
local DEFAULT_TIMEOUT = 36000    -- game ticks (10 game minutes)
local MAX_TIMEOUT = 216000       -- timeout_ticks cap (1 game hour)
local CHILD_WALK_TIMEOUT = 3600
local CHILD_MINE_TIMEOUT = 3600
local GATHER_RADII = {12, 32, 64, 100}
local DRILL = "burner-mining-drill"
local DRILL_VECTOR = {x = -0.35, y = -1.3}   -- measured live 2026-12-06 (vector_to_place_result, north)
local OUTPUT_ITEM = {furnace = "stone-furnace", chest = "wooden-chest"}
local BUILD_TOL = 3              -- walk this close to a build spot (centre), never onto it
local SERVICE_TOL = 4
local MAX_SERVICE = 40

---------------------------------------------------------------- helpers

local function fmtpos(p)
  return string.format("(%.1f, %.1f)", p.x, p.y)
end

local function fmt_items(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. " ×" .. t[k] end
  if #parts == 0 then return "ничего" end
  return table.concat(parts, ", ")
end

local function main_inv(p) return p.get_main_inventory() end

local function have(p, item)
  local inv = main_inv(p)
  return inv and inv.get_item_count(item) or 0
end

local function step(job, text)
  local s = job.steps
  s[#s + 1] = text
  if #s > MAX_STEPS then
    table.remove(s, 1)
    job.steps_dropped = (job.steps_dropped or 0) + 1
  end
end

local function close(job, state, reason, summary)
  job.summary_ru = summary
  jobs.finish(job, state, reason)
end

local function new_macro(kind, p, params, timeout)
  params.macro = true
  -- capped: every macro must end on its own (1 game hour at most)
  params.timeout = math.min(MAX_TIMEOUT, math.max(60, math.floor(tonumber(timeout) or DEFAULT_TIMEOUT)))
  local job = jobs.create(kind, p, params)
  job.steps = {}
  job.result = {}
  job.fails = 0
  return job
end

local function adopt(job, child, wait)
  child.parent = job.id
  job.child_id = child.id
  job.wait = wait
end

local function walk_to(job, p, to, tol, why, wait)
  local child = jobs.start_walk(p, {to = {x = to.x, y = to.y}, tol = tol, timeout = CHILD_WALK_TIMEOUT, pathfind = true})
  adopt(job, child, wait or "walk")
  if why then step(job, why) end
end

-- Step away from a spot the character itself may be blocking (then the build is retried once).
local function step_aside(job, p, spot)
  local dx, dy = p.position.x - spot.x, p.position.y - spot.y
  local d = math.sqrt(dx * dx + dy * dy)
  if d < 0.1 then dx, dy, d = 0, 1, 1 end
  local to = {x = spot.x + dx / d * 3.5, y = spot.y + dy / d * 3.5}
  walk_to(job, p, to, 0.5, "отхожу с места стройки " .. fmtpos(spot), "aside")
end

-- {item, count|per_entity} argument; returns nil or {item=, n=}
local function item_arg(v, what, key)
  if v == nil then return nil end
  if type(v) ~= "table" or type(v.item) ~= "string" or not prototypes.item[v.item] then
    U.fail("BAD_ARGS", what .. " must be {item, " .. key .. "} with a known item")
  end
  local n = math.floor(tonumber(v[key]) or 0)
  if n < 1 then U.fail("BAD_ARGS", what .. "." .. key .. " must be >= 1") end
  return {item = v.item, n = n}
end

local function missing_from(p, need)
  local miss
  for item, n in pairs(need) do
    local h = have(p, item)
    if h < n then
      miss = miss or {}
      miss[item] = n - h
    end
  end
  return miss
end

local function count_arg(v, max)
  local n = math.floor(tonumber(v) or 0)
  if n < 1 or n > max then U.fail("BAD_ARGS", "count must be 1.." .. max) end
  return n
end

-- pcall around ab_build: returns (entity, result) or (nil, {code=, msg=})
local function try_build(p, item, pos, dir, exact)
  local ok, res, ent = pcall(B.build, p, item, pos, dir, exact)
  if ok then return ent, res end
  if type(res) == "table" and res.ab_err then return nil, {code = res.code, msg = res.msg} end
  return nil, {code = "LUA_ERROR", msg = tostring(res)}
end

local function blocked_by_me(err, p, pos)
  return (err.code == "BLOCKED" or err.code == "CANNOT_BUILD") and U.dist(p.position, pos) < 2.6
end

-- Put spec {item, n} into the entity's `role` inventory, topping up to n when `top_up`.
local function put(job, p, e, role, item, n, top_up, label)
  local inv = E.inventories(e)[role]
  if not inv then return 0, "нет инвентаря " .. role end
  if not p.can_reach_entity(e) then return 0, "вне досягаемости" end
  local want = n
  if top_up then want = n - inv.get_item_count(item) end
  if want <= 0 then return 0 end
  local moved, why = transfer.move(main_inv(p), inv, item, want,
    {direction = "put", entity = e.name, unit_number = e.unit_number, inventory = label or role, macro = job.id})
  return moved, why
end

---------------------------------------------------------------- tick driver

local RUN, WATCH = {}, {}

local function handler(job, p, tick)
  if tick - job.started_tick > job.params.timeout then
    return close(job, "stuck", "TIMEOUT", string.format("Макрос не уложился в %d тиков; шаги: %s", job.params.timeout,
      job.steps[#job.steps] or "-"))
  end
  local child
  if job.child_id then
    child = st.get().jobs[job.child_id]
    if child and ACTIVE[child.state] then
      local w = WATCH[job.kind]
      if w then w(job, p, tick, child) end
      return
    end
    job.child_id = nil
    child = child or {state = "failed", reason = "CHILD_LOST", kind = job.wait}
    if child.state == "cancelled" and child.reason ~= "parent" then
      if child.reason == "superseded" then
        return close(job, "cancelled", "SUPERSEDED", "Макрос прерван: персонажу дали другую команду движения/добычи")
      end
      return close(job, "cancelled", "CANCELLED", "Макрос отменён вместе с его шагом")
    end
  end
  local wait = job.wait
  job.wait = nil
  return RUN[job.kind](job, p, tick, child, wait)
end

---------------------------------------------------------------- macro.gather

local function key(pos) return string.format("%.1f:%.1f", pos.x, pos.y) end

local function yields(job, e, item)
  local cache = job.yield_cache
  local v = cache[e.name]
  if v ~= nil then return v end
  v = e.name == item
  local ok, mp = pcall(function() return e.prototype.mineable_properties end)
  if ok and type(mp) == "table" then
    if (mp.fluid_amount or 0) > 0 or mp.required_fluid then
      v = false                       -- needs a fluid (uranium): not by hand
    elseif type(mp.products) == "table" then
      for _, pr in ipairs(mp.products) do if pr.name == item then v = true end end
    end
  elseif e.type == "tree" and item == "wood" then
    v = true
  end
  cache[e.name] = v
  return v
end

-- An own building stands on this resource tile (the character cannot select the ore there).
local function covered(p, e)
  for _, o in ipairs(p.surface.find_entities_filtered{position = e.position, force = p.force}) do
    if o.type ~= "character" and o.type ~= "entity-ghost" then return true end
  end
  return false
end

local function find_target(job, p)
  local prm = job.params
  local center = prm.near or p.position
  -- contract: nearest to `near` when given, else to the character
  local me = center
  for _, types in ipairs(prm.types) do
    for _, r in ipairs(GATHER_RADII) do
      local cands = {}
      for _, e in ipairs(p.surface.find_entities_filtered{position = center, radius = r, type = types}) do
        local ok_e = prm.salvage and e.name:sub(1, 10) == "crash-site" or (not prm.salvage and yields(job, e, prm.item))
        if e.valid and not job.black[key(e.position)] and ok_e then
          cands[#cands + 1] = {e = e, d = U.dist(e.position, me)}
        end
      end
      table.sort(cands, function(a, b) return a.d < b.d end)
      for i, c in ipairs(cands) do
        if i > 60 then break end
        if c.e.type ~= "resource" or not covered(p, c.e) then return c.e end
        job.black[key(c.e.position)] = true
      end
    end
  end
  return nil
end

local function gather_full(job, p)
  local prm = job.params
  return close(job, "failed", "INVENTORY_FULL", string.format("Инвентарь полон: %s больше не помещается; добыто +%d из %d",
    prm.item, job.result.gained or 0, prm.count))
end

local function gather_done(job)
  local prm = job.params
  return close(job, "done", nil, string.format("Добыто %s: +%d (цель %d) у %s", prm.item, job.result.gained, prm.count,
    fmtpos(job.result.position)))
end

local function gather_update(job, p)
  local gained = have(p, job.params.item) - job.base
  job.result.gained = gained
  job.result.position = U.rpos(p.position)
  job.progress.gained = gained
  return gained
end

-- Current target could not be used: remember it, count the failure, maybe give up.
local function target_failed(job, child_state, msg)
  if job.target_pos then job.black[key(job.target_pos)] = true end
  job.target_e, job.target_pos = nil, nil
  job.fails = job.fails + 1
  step(job, msg)
  if job.fails >= MAX_FAILS then
    local prm = job.params
    return close(job, child_state == "stuck" and "stuck" or "failed", "UNREACHABLE",
      string.format("Не удалось добыть %s: %d целей недоступны или застряли; добыто +%d из %d", prm.item, job.fails,
        job.result.gained or 0, prm.count))
  end
end

WATCH["macro.gather"] = function(job, p)
  local gained = gather_update(job, p)
  if gained >= job.params.count then return gather_done(job) end
  local inv = main_inv(p)
  if inv and inv.get_insertable_count(job.params.item) == 0 then return gather_full(job, p) end
end

RUN["macro.gather"] = function(job, p, tick, child, wait)
  local prm = job.params
  local gained = gather_update(job, p)
  if gained >= prm.count then return gather_done(job) end
  local inv = main_inv(p)
  if not inv then return close(job, "failed", "NO_CHARACTER", "Нет инвентаря персонажа") end
  if inv.get_insertable_count(prm.item) == 0 then return gather_full(job, p) end
  local arrived = false
  if wait == "walk" then
    if child.state ~= "done" then
      return target_failed(job, child.state, string.format("не дошёл до цели %s: %s", fmtpos(job.target_pos or p.position),
        child.reason or child.state))
    end
    arrived = true
  elseif wait == "mine" then
    if child.state ~= "done" then
      return target_failed(job, child.state, "добыча остановилась: " .. tostring(child.reason or child.state))
    end
  end
  local e = job.target_e
  if not (e and e.valid) then
    arrived = false
    e = find_target(job, p)
    if not e then
      return close(job, "failed", "NO_TARGET", string.format("Не нашёл %s в радиусе %d клеток; добыто +%d из %d",
        prm.item, GATHER_RADII[#GATHER_RADII], gained, prm.count))
    end
    job.target_e, job.target_pos = e, U.rpos(e.position)
    step(job, string.format("цель %s %s", e.name, fmtpos(e.position)))
  end
  if not jobs.in_reach(p, e) then
    if arrived then return target_failed(job, "failed", "после ходьбы цель всё ещё вне досягаемости") end
    return walk_to(job, p, e.position, e.type == "resource" and 1.5 or 2.5)
  end
  local mine = jobs.create("mine", p, {position = U.rpos(e.position), name = e.name, type = e.type,
                                       count = prm.count - gained, timeout = CHILD_MINE_TIMEOUT})
  mine.entity = e
  adopt(job, mine, "mine")
end
jobs.handlers["macro.gather"] = handler

OPS["macro.gather"] = function(args)
  local p = U.player(args)
  local item = args.item
  if type(item) ~= "string" or not prototypes.item[item] then U.fail("BAD_ARGS", "unknown item: " .. tostring(item)) end
  local n = count_arg(args.count, 5000)
  local near = args.near ~= nil and U.pos(args.near, "near") or nil
  -- stone: boulders first (owner's advice 2026-12-07: one rock gives dozens of stone, far faster than an ore patch)
  local types = item == "wood" and {{"tree"}} or item == "stone" and {{"simple-entity"}, {"resource"}}
    or {{"resource"}, {"simple-entity"}}
  -- 0.8.3: rocks_only (the server's idle autopilot) never hand-mines an ore patch
  if args.rocks_only then types = {{"simple-entity"}} end
  -- 0.8.3 (owner 2026-12-07: «разбирай корабль»): salvage the crash-site wreck; any of its pieces,
  -- progress counted in `item` (iron-plate)
  local salvage = args.salvage == true
  if salvage then types = {{"simple-entity-with-owner", "container"}} end
  local job = new_macro("macro.gather", p, {item = item, count = n, near = near, types = types, salvage = salvage},
    args.timeout_ticks)
  job.base = have(p, item)
  job.black = {}
  job.yield_cache = {}
  job.result = {gained = 0, position = U.rpos(p.position)}
  step(job, string.format("старт: %s ×%d, в инвентаре %d", item, n, job.base))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.craft

-- Same-name recipe the character can hand-craft, and how many of `item` one run makes.
local function hand_recipe(p, item)
  local r = p.force.recipes[item]
  if not (r and r.enabled) then return nil end
  if E.hand_craftable(p, r) == false then return nil end
  for _, pr in ipairs(r.products) do
    if pr.name == item then return r, (pr.amount or pr.amount_max or 1) end
  end
  return nil
end

-- Plan: intermediates first (post-order), the target recipe last. Uses the inventory as it is.
local function plan_craft(p, recipe, runs)
  local avail = {}
  local inv = main_inv(p)
  for _, it in ipairs(inv and inv.get_contents() or {}) do avail[it.name] = (avail[it.name] or 0) + it.count end
  local steps, missing = {}, {}
  local need, craft
  function need(item, n, depth)
    local h = avail[item] or 0
    local use = math.min(h, n)
    avail[item] = h - use
    n = n - use
    if n <= 0 then return end
    local r, per = hand_recipe(p, item)
    if not r or depth > 8 then
      missing[item] = (missing[item] or 0) + n
      return
    end
    local k = math.ceil(n / per)
    craft(r, k, depth + 1)
    avail[item] = (avail[item] or 0) + k * per - n
  end
  function craft(r, k, depth)
    for _, ing in ipairs(r.ingredients) do
      if ing.type == "fluid" then
        missing[ing.name] = (missing[ing.name] or 0) + ing.amount * k
      else
        need(ing.name, ing.amount * k, depth)
      end
    end
    steps[#steps + 1] = {recipe = r.name, count = k, done = 0}
  end
  craft(recipe, runs, 0)
  return steps, missing
end

local function plan_text(plan)
  local parts = {}
  for _, s in ipairs(plan) do parts[#parts + 1] = s.recipe .. " ×" .. s.count end
  return table.concat(parts, " → ")
end

RUN["macro.craft"] = function(job, p, tick, child, wait)
  local prm = job.params
  local plan = job.plan
  if wait == "craft" then
    local cur = plan[job.pi]
    local started = (child.params and child.params.started) or 0   -- CHILD_LOST stub has no params
    local made = math.min(child.crafted or 0, started)
    if child.state == "done" and made == 0 and started > 0 then
      -- the queue ended without a craft event of this recipe: trust the queue
      made = started
    end
    cur.done = cur.done + made
    if job.pi == #plan then job.result.crafted = job.result.crafted + made end
    job.progress.crafted = job.result.crafted
    if child.state ~= "done" then
      return close(job, "failed", "CRAFT_" .. string.upper(child.state),
        string.format("Крафт %s прервался (%s); готово %d из %d", cur.recipe, child.reason or child.state,
          job.result.crafted, prm.count))
    end
    if cur.done >= cur.count then job.pi = job.pi + 1 end
  end
  if job.pi > #plan then
    return close(job, "done", nil, string.format("Скрафчено %s ×%d", prm.recipe, job.result.crafted))
  end
  local cur = plan[job.pi]
  local left = cur.count - cur.done
  local can = p.get_craftable_count(cur.recipe)
  if can < 1 then
    local _, missing = plan_craft(p, p.force.recipes[cur.recipe], left)
    job.result.missing = missing
    return close(job, "failed", "MISSING_ITEMS", string.format("Не хватает для %s ×%d: %s", cur.recipe, left,
      fmt_items(missing)))
  end
  local k = math.min(left, can)
  local started = p.begin_crafting{recipe = cur.recipe, count = k, silent = true}
  if not started or started < 1 then
    return close(job, "failed", "CANNOT_CRAFT", "Игра не начала крафт " .. cur.recipe)
  end
  local c = jobs.create("craft", p, {recipe = cur.recipe, started = started, timeout = 36000})
  adopt(job, c, "craft")
  step(job, string.format("крафт %s ×%d", cur.recipe, started))
end
jobs.handlers["macro.craft"] = handler

OPS["macro.craft"] = function(args)
  local p = U.player(args)
  local name = args.recipe
  local r = type(name) == "string" and p.force.recipes[name] or nil
  if not r then U.fail("BAD_ARGS", "unknown recipe: " .. tostring(name)) end
  if not r.enabled then U.fail("RECIPE_LOCKED", name .. " is not researched") end
  if E.hand_craftable(p, r) == false then U.fail("CANNOT_CRAFT", name .. " cannot be crafted by hand") end
  local n = count_arg(args.count, 1000)
  local job = new_macro("macro.craft", p, {recipe = name, count = n, parallel = true}, args.timeout_ticks)
  job.result = {crafted = 0, missing = {}}
  local plan, missing = plan_craft(p, r, n)
  if next(missing) then
    job.result.missing = missing
    close(job, "failed", "MISSING_ITEMS", string.format("Не хватает для %s ×%d: %s", name, n, fmt_items(missing)))
    return jobs.view(job)
  end
  job.plan = plan
  job.pi = 1
  step(job, "план: " .. plan_text(plan))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.place

RUN["macro.place"] = function(job, p, tick, child, wait)
  local prm = job.params
  local pos = prm.position
  if not job.built then
    local far = U.dist(p.position, pos) > p.build_distance - 1
    if wait == "walk" and child.state ~= "done" and far then
      return close(job, "failed", "UNREACHABLE", string.format("Не смог подойти к месту стройки %s: %s", fmtpos(pos),
        child.reason or child.state))
    end
    if far and wait ~= "walk" then
      return walk_to(job, p, pos, BUILD_TOL, "иду к месту стройки " .. fmtpos(pos))
    end
    local e, err = try_build(p, prm.item, pos, prm.direction)
    if not e then
      if blocked_by_me(err, p, pos) and not job.aside then
        job.aside = true
        return step_aside(job, p, pos)
      end
      return close(job, "failed", err.code, string.format("Не удалось поставить %s в %s: %s", prm.item, fmtpos(pos),
        err.msg or err.code))
    end
    job.built = e
    step(job, string.format("поставил %s %s", e.name, fmtpos(e.position)))
  end
  local e = job.built
  if not e.valid then return close(job, "failed", "ENTITY_GONE", "Поставленный объект исчез") end
  local fuel_added, input_added = 0, 0
  if prm.fuel then
    local why
    fuel_added, why = put(job, p, e, "fuel", prm.fuel.item, prm.fuel.n, false)
    if fuel_added < prm.fuel.n then step(job, "топливо: " .. fuel_added .. " из " .. prm.fuel.n .. (why and (" — " .. why) or "")) end
  end
  if prm.input then
    local why
    input_added, why = put(job, p, e, "input", prm.input.item, prm.input.n, false)
    if input_added < prm.input.n then step(job, "сырьё: " .. input_added .. " из " .. prm.input.n .. (why and (" — " .. why) or "")) end
  end
  job.result = {unit_number = e.unit_number, position = U.rpos(e.position), status = E.status_name(e),
                fuel_added = fuel_added, input_added = input_added}
  local extra = ""
  if prm.fuel then extra = extra .. string.format(", топливо %s ×%d", prm.fuel.item, fuel_added) end
  if prm.input then extra = extra .. string.format(", сырьё %s ×%d", prm.input.item, input_added) end
  return close(job, "done", nil, string.format("Поставил %s в %s%s", e.name, fmtpos(e.position), extra))
end
jobs.handlers["macro.place"] = handler

OPS["macro.place"] = function(args)
  local p = U.player(args)
  local item = args.name or args.item
  B.place_result(item)
  local pos = U.pos(args.position)
  local dir = U.direction(args.direction, defines.direction.north)
  local fuel = item_arg(args.fuel, "fuel", "count")
  local input = item_arg(args.input, "input", "count")
  local job = new_macro("macro.place", p, {item = item, position = pos, direction = dir, fuel = fuel, input = input},
    args.timeout_ticks)
  local need = {[item] = 1}
  if fuel then need[fuel.item] = (need[fuel.item] or 0) + fuel.n end
  if input then need[input.item] = (need[input.item] or 0) + input.n end
  local miss = missing_from(p, need)
  if miss then
    job.result = {missing = miss}
    close(job, "failed", "MISSING_ITEMS", "Не хватает в инвентаре: " .. fmt_items(miss))
  end
  return jobs.view(job)
end

---------------------------------------------------------------- macro.place_blueprint

local BP_MAX_FAILS = 10          -- entities that did not stand before the macro stops
local BP_BUILDS_PER_TICK = 6
local BP_FAILED_KEEP = 40        -- failed[] entries kept in the result
local BP_TICKS_PER_ENTITY = 600

-- Build order class: the pump first (its tiles decide the site), then machines, pipes, inserters,
-- belts, poles. Underground belts: the entrance before the exit.
local function bp_class(e)
  local t = e.ptype
  if t == "offshore-pump" then return 0 end
  if t == "pipe" or t == "pipe-to-ground" then return 2 end
  if t == "inserter" then return 3 end
  if t == "transport-belt" or t == "underground-belt" or t == "splitter" or t == "loader" or t == "loader-1x1" then return 4 end
  if t == "electric-pole" or t == "lamp" then return 5 end
  return 1
end

-- Queue: by class, inside a class a greedy nearest-neighbour walk from `from`.
local function bp_queue(world, from)
  local buckets = {}
  for _, w in ipairs(world) do
    local c = bp_class(w.ent)
    buckets[c] = buckets[c] or {}
    local b = buckets[c]
    b[#b + 1] = w
  end
  local queue, cur = {}, from
  for c = 0, 5 do
    local list = buckets[c]
    if list then
      local left = #list
      local used = {}
      while left > 0 do
        local bi, bd
        for i, w in ipairs(list) do
          if not used[i] then
            local d = U.dist(cur, w)
            -- underground exit after its entrance: bias the entrance by a small distance bonus
            if w.ent.type == "output" then d = d + 1000 end
            if not bd or d < bd then bi, bd = i, d end
          end
        end
        used[bi] = true
        left = left - 1
        local w = list[bi]
        queue[#queue + 1] = {item = w.ent.item, name = w.ent.name, pos = {x = w.x, y = w.y}, dir = w.dir,
                             recipe = w.ent.recipe, ptype = w.ent.ptype, ug = w.ent.type, fuel = w.ent.fuel}
        cur = w
      end
    end
  end
  return queue
end

local function bp_fail(job, t, code, msg)
  local r = job.result
  r.failed_total = (r.failed_total or 0) + 1
  if #r.failed < BP_FAILED_KEEP then
    r.failed[#r.failed + 1] = {name = t.name, position = {x = t.pos.x, y = t.pos.y}, reason = code}
  end
  step(job, string.format("не встал %s в %s: %s", t.name, fmtpos(t.pos), code))
  job.cur = nil
  job.fails = job.fails + 1
end

local function bp_finish(job)
  local r, prm = job.result, job.params
  local total = #job.queue
  local at = string.format("(%d, %d)", prm.position.x, prm.position.y)
  if r.placed >= total then
    return close(job, "done", nil, string.format("Поставил чертёж целиком: %d объектов у %s%s", r.placed, at,
      r.fuel_added > 0 and (", топлива +" .. r.fuel_added) or ""))
  end
  if r.placed > 0 then
    return close(job, "done", "PARTIAL", string.format("Поставил %d из %d объектов чертежа у %s; не встали: %d",
      r.placed, total, at, r.failed_total or #r.failed))
  end
  local first = r.failed[1] and r.failed[1].reason or "NO_BUILD"
  return close(job, "failed", first, string.format("Не поставил ни одного объекта чертежа у %s (%s)", at, first))
end

-- After a successful build: the blueprint's direction, recipe, fuel.
local function bp_after(job, p, t, e)
  local prm = job.params
  local res = job.result
  local okd, sup = pcall(function() return e.supports_direction end)
  if okd and sup then
    local okc, cur = pcall(function() return e.direction end)
    if okc and cur ~= t.dir then
      local okw = pcall(function() e.direction = t.dir end)
      res.rotated_fix = (res.rotated_fix or 0) + (okw and 1 or 0)
      if not okw then res.direction_mismatch = (res.direction_mismatch or 0) + 1 end
    end
  end
  if t.ug then
    local okt, ty = pcall(function() return e.belt_to_ground_type end)
    if okt and ty and ty ~= t.ug then res.underground_mismatch = (res.underground_mismatch or 0) + 1 end
  end
  if t.recipe and prm.set_recipes and e.type == "assembling-machine" then
    local r = p.force.recipes[t.recipe]
    if r and r.enabled then
      local okr, removed = pcall(function() return e.set_recipe(t.recipe) end)
      if okr then
        transfer.restore(main_inv(p), removed)
        res.recipes_set = res.recipes_set + 1
      else
        res.recipes_failed[#res.recipes_failed + 1] = t.recipe
      end
    else
      res.recipes_failed[#res.recipes_failed + 1] = t.recipe
    end
  end
  if prm.fuel and t.fuel then
    local moved, why = put(job, p, e, "fuel", prm.fuel.item, prm.fuel.n, false)
    res.fuel_added = res.fuel_added + moved
    if moved < prm.fuel.n then step(job, string.format("топливо в %s: %d из %d%s", t.name, moved, prm.fuel.n,
      why and (" — " .. why) or "")) end
  end
  if e.unit_number then res.unit_numbers[#res.unit_numbers + 1] = e.unit_number end
  res.placed = res.placed + 1
  job.progress.placed = res.placed
  job.progress.total = #job.queue
end

RUN["macro.place_blueprint"] = function(job, p, tick, child, wait)
  local t = job.cur
  if t and wait == "walk" and child.state ~= "done"
      and U.dist(p.position, t.pos) > p.build_distance - 1.5 then
    bp_fail(job, t, "UNREACHABLE", child.reason or child.state)
    t = nil
  end
  local builds = 0
  while builds < BP_BUILDS_PER_TICK do
    if job.fails >= BP_MAX_FAILS then
      local r = job.result
      return close(job, r.placed > 0 and "done" or "failed", "TOO_MANY_FAILURES",
        string.format("Остановился: %d объектов не встали; поставлено %d из %d", job.fails, r.placed, #job.queue))
    end
    t = job.cur
    if not t then
      if job.qi > #job.queue then return bp_finish(job) end
      t = job.queue[job.qi]
      job.qi = job.qi + 1
      job.cur = t
      t.walks = 0
    end
    if U.dist(p.position, t.pos) > p.build_distance - 1.5 then
      if t.walks >= 2 then
        bp_fail(job, t, "UNREACHABLE", "walked twice")
      else
        t.walks = t.walks + 1
        return walk_to(job, p, t.pos, BUILD_TOL, "иду к " .. t.name .. " " .. fmtpos(t.pos))
      end
    else
      local e, err = try_build(p, t.item, t.pos, t.dir, true)
      if not e then
        if blocked_by_me(err, p, t.pos) and not t.aside then
          t.aside = true
          return step_aside(job, p, t.pos)
        end
        bp_fail(job, t, err.code, err.msg)
      else
        bp_after(job, p, t, e)
        job.cur = nil
        builds = builds + 1
      end
    end
  end
end
jobs.handlers["macro.place_blueprint"] = handler

OPS["macro.place_blueprint"] = function(args)
  local p = U.player(args)
  local d = BP.rotation_arg(args.direction, 0)
  local pos = U.pos(args.position)
  local ax, ay = math.floor(pos.x + 0.5), math.floor(pos.y + 0.5)
  local fuel = item_arg(args.fuel, "fuel", "per_entity")
  local set_recipes = args.set_recipes ~= false
  local bp = BP.prepare(BP.decode(args.string))
  local world = BP.place_at(bp, ax, ay, d)
  local need = {}
  for item, n in pairs(bp.items) do need[item] = n end
  if fuel and bp.fuel_entities > 0 then need[fuel.item] = (need[fuel.item] or 0) + fuel.n * bp.fuel_entities end
  local timeout = args.timeout_ticks or math.min(MAX_TIMEOUT, math.max(DEFAULT_TIMEOUT, bp.n * BP_TICKS_PER_ENTITY))
  local job = new_macro("macro.place_blueprint", p,
    {position = {x = ax, y = ay}, direction = d, fuel = fuel, set_recipes = set_recipes}, timeout)
  job.queue = {}
  job.qi = 1
  job.result = {placed = 0, failed = {}, unit_numbers = {}, total = bp.n, fuel_added = 0, recipes_set = 0,
                recipes_failed = {}, anchor = {x = ax, y = ay}, direction = d}
  local miss = missing_from(p, need)
  if miss then
    job.result.missing = miss
    close(job, "failed", "MISSING_ITEMS", "Не хватает в инвентаре: " .. fmt_items(miss))
    return jobs.view(job)
  end
  -- tile-dependent entities (offshore pump, drills): checked against the map before anything is built
  for _, w in ipairs(world) do
    if BP.TILE_DEPENDENT[w.ent.ptype] and not BP.can_place(p.surface, p.force, w.ent.name, w.x, w.y, w.dir) then
      job.result.failed[#job.result.failed + 1] = {name = w.ent.name, position = {x = w.x, y = w.y}, reason = "BLOCKED"}
    end
  end
  if #job.result.failed > 0 then
    local f = job.result.failed[1]
    close(job, "failed", "SITE_BLOCKED", string.format("Место не подходит: %s в %s не встаёт (берег/вода/помехи); ничего не строил",
      f.name, fmtpos(f.position)))
    return jobs.view(job)
  end
  job.queue = bp_queue(world, p.position)
  step(job, string.format("старт: чертёж %d объектов у (%d, %d), поворот %d", bp.n, ax, ay, d))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.drill_line

local function drill_vector()
  local ok, v = pcall(function() return prototypes.entity[DRILL].vector_to_place_result end)
  if ok and type(v) == "table" then
    local x, y = v.x or v[1], v.y or v[2]
    if type(x) == "number" and type(y) == "number" then return {x = x, y = y} end
  end
  return DRILL_VECTOR
end

-- Output entity position for a north-facing burner drill centred at `spot` (integer x,y).
-- The drop point (spot + vector) lies just above the drill; the output covers it and touches
-- the drill's north edge without overlapping it.
local function output_pos(spot, kind)
  if kind == "furnace" then return {x = spot.x, y = spot.y - 2} end
  local v = drill_vector()
  local x = math.floor(spot.x + v.x) + 0.5
  local y = math.min(math.floor(spot.y + v.y) + 0.5, spot.y - 1.5)
  return {x = x, y = y}
end

local function can_place(p, name, pos)
  local surf = p.surface
  local ok, res = pcall(function()
    return surf.can_place_entity{name = name, position = pos, direction = defines.direction.north, force = p.force,
                                 build_check_type = defines.build_check_type.manual}
  end)
  return ok and res == true
end

-- Free 2x2 spots fully on `resource`, nearest to `center` first (at most 300; search radius up to 128).
local function drill_spots(p, resource, center, want)
  local spots = {}
  for _, r in ipairs({16, 32, 64, 128}) do
    local list = p.surface.find_entities_filtered{name = resource, type = "resource", position = center, radius = r}
    local tiles = {}
    for _, e in ipairs(list) do tiles[math.floor(e.position.x) .. ":" .. math.floor(e.position.y)] = true end
    spots = {}
    for _, e in ipairs(list) do
      local tx, ty = math.floor(e.position.x), math.floor(e.position.y)
      -- the drill whose top-left tile is (tx,ty): every tile under it must hold the resource
      if tiles[(tx + 1) .. ":" .. ty] and tiles[tx .. ":" .. (ty + 1)] and tiles[(tx + 1) .. ":" .. (ty + 1)] then
        spots[#spots + 1] = {x = tx + 1, y = ty + 1, d = U.dist({x = tx + 1, y = ty + 1}, center)}
      end
    end
    if #spots >= want * 4 then break end
  end
  table.sort(spots, function(a, b) return a.d < b.d end)
  local out = {}
  for i = 1, math.min(#spots, 300) do out[i] = {x = spots[i].x, y = spots[i].y} end
  return out
end

local function drill_finish(job, why)
  local prm = job.params
  local n = #job.placed
  job.result.placed = job.placed
  if n >= prm.count then
    return close(job, "done", nil, string.format("Поставил %d бур(а) на %s с выходом %s, топливо %s ×%d на каждый",
      n, prm.resource, prm.output, prm.fuel.item, prm.fuel.n))
  end
  job.result.skipped_reason = why
  if n > 0 then
    return close(job, "done", "PARTIAL", string.format("Поставил %d из %d буров на %s: %s", n, prm.count, prm.resource, why))
  end
  return close(job, "failed", "NO_SPOT", string.format("Не поставил ни одного бура на %s: %s", prm.resource, why))
end

local function spot_failed(job, msg)
  job.fails = job.fails + 1
  job.cur = nil
  step(job, msg)
  if job.fails >= MAX_FAILS then return drill_finish(job, "слишком много неудачных мест (" .. job.fails .. ")") end
end

RUN["macro.drill_line"] = function(job, p, tick, child, wait)
  local prm = job.params
  local out_item = OUTPUT_ITEM[prm.output]
  local cur = job.cur
  if cur and wait == "walk" and child.state ~= "done" and U.dist(p.position, cur.spot) > p.build_distance - 1.5 then
    return spot_failed(job, string.format("не дошёл до %s: %s", fmtpos(cur.spot), child.reason or child.state))
  end
  if not cur then
    if #job.placed >= prm.count then return drill_finish(job) end
    while job.ci <= #job.spots do
      local s = job.spots[job.ci]
      job.ci = job.ci + 1
      if can_place(p, DRILL, s) and (not out_item or can_place(p, out_item, output_pos(s, prm.output))) then
        cur = {spot = s}
        break
      end
    end
    if not cur then return drill_finish(job, "нет свободных мест на залежи") end
    job.cur = cur
    wait = nil
  end
  if not cur.drill then
    if U.dist(p.position, cur.spot) > p.build_distance - 1.5 and wait ~= "walk" then
      return walk_to(job, p, cur.spot, BUILD_TOL, "иду к месту бура " .. fmtpos(cur.spot))
    end
    local e, err = try_build(p, DRILL, cur.spot, defines.direction.north)
    if not e then
      if blocked_by_me(err, p, cur.spot) and not cur.aside then
        cur.aside = true
        return step_aside(job, p, cur.spot)
      end
      return spot_failed(job, string.format("бур не встал в %s: %s", fmtpos(cur.spot), err.code))
    end
    cur.drill = e
  end
  if not cur.drill.valid then   -- removed while the character stepped aside for the output
    return spot_failed(job, string.format("бур в %s исчез", fmtpos(cur.spot)))
  end
  if out_item and not cur.out and not cur.out_failed then
    local op = output_pos(cur.spot, prm.output)
    local e, err = try_build(p, out_item, op, defines.direction.north)
    if not e then
      if blocked_by_me(err, p, op) and not cur.aside_out then
        cur.aside_out = true
        return step_aside(job, p, op)
      end
      cur.out_failed = err.code
      step(job, string.format("%s не встал в %s: %s — руда падает на землю", out_item, fmtpos(op), err.code))
    else
      cur.out = e
    end
  end
  local fuel = 0
  fuel = fuel + (put(job, p, cur.drill, "fuel", prm.fuel.item, prm.fuel.n, true))
  if cur.out and prm.output == "furnace" then
    fuel = fuel + (put(job, p, cur.out, "fuel", prm.fuel.item, prm.fuel.n, true))
  end
  local row = {drill = cur.drill.unit_number, position = U.rpos(cur.drill.position),
               output = cur.out and cur.out.unit_number or nil, output_position = cur.out and U.rpos(cur.out.position) or nil}
  job.placed[#job.placed + 1] = row
  job.progress.placed = #job.placed
  step(job, string.format("бур %d/%d в %s%s, топлива %d", #job.placed, prm.count, fmtpos(row.position),
    cur.out and (" + " .. cur.out.name) or "", fuel))
  job.cur = nil
  if #job.placed >= prm.count then return drill_finish(job) end
end
jobs.handlers["macro.drill_line"] = handler

OPS["macro.drill_line"] = function(args)
  local p = U.player(args)
  local resource = args.resource
  if type(resource) ~= "string" or resource == "" then U.fail("BAD_ARGS", "resource required (e.g. iron-ore)") end
  local okp, rp = pcall(function() return prototypes.entity[resource] end)
  if okp and prototypes.entity and not rp then U.fail("BAD_ARGS", "unknown resource: " .. resource) end
  local n = count_arg(args.count, 20)
  local output = args.output or "furnace"
  if output ~= "furnace" and output ~= "chest" and output ~= "none" then
    U.fail("BAD_ARGS", "output must be furnace|chest|none")
  end
  local fuel = item_arg(args.fuel, "fuel", "per_entity")
  if not fuel then U.fail("BAD_ARGS", "fuel {item, per_entity} required") end
  local near = args.near ~= nil and U.pos(args.near, "near") or nil
  local job = new_macro("macro.drill_line", p, {resource = resource, count = n, output = output, fuel = fuel, near = near},
    args.timeout_ticks)
  job.placed = {}
  job.result = {placed = {}}
  local need = {[DRILL] = n}
  local out_item = OUTPUT_ITEM[output]
  if out_item then need[out_item] = (need[out_item] or 0) + n end
  local fuelled = n + (output == "furnace" and n or 0)
  need[fuel.item] = (need[fuel.item] or 0) + fuel.n * fuelled
  local miss = missing_from(p, need)
  if miss then
    job.result.missing = miss
    close(job, "failed", "MISSING_ITEMS", "Не хватает в инвентаре: " .. fmt_items(miss))
    return jobs.view(job)
  end
  local center = near or p.position
  job.spots = drill_spots(p, resource, center, n)
  job.ci = 1
  if #job.spots == 0 then
    job.result.skipped_reason = "нет участков 2×2 целиком на " .. resource .. " в радиусе 128"
    close(job, "failed", "NO_SPOT", "Не нашёл места под бур: " .. job.result.skipped_reason)
    return jobs.view(job)
  end
  step(job, string.format("старт: %d бур(а) на %s, кандидатов %d, ближайший %s", n, resource, #job.spots,
    fmtpos(job.spots[1])))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.service

local SKIP_SERVICE = {character = true, ["entity-ghost"] = true, resource = true, ["item-entity"] = true}

local function service_one(job, p, e)
  local prm = job.params
  local roles = E.inventories(e)
  local res = job.result
  local touched = false
  if prm.fuel and roles.fuel then
    touched = true
    local moved = put(job, p, e, "fuel", prm.fuel.item, prm.fuel.n, true)
    res.fuel_added = res.fuel_added + moved
    if have(p, prm.fuel.item) == 0 and not job.out_of_fuel then
      job.out_of_fuel = true
      step(job, "топливо " .. prm.fuel.item .. " кончилось в инвентаре")
    end
  end
  if prm.collect then
    local main = main_inv(p)
    for _, item in ipairs(prm.collect) do
      for _, role in ipairs({"output", "chest"}) do
        local inv = roles[role]
        if inv then
          touched = true
          local n = inv.get_item_count(item)
          if n > 0 then
            local moved = transfer.move(inv, main, item, n,
              {direction = "take", entity = e.name, unit_number = e.unit_number, inventory = role, macro = job.id})
            res.collected[item] = (res.collected[item] or 0) + moved
            if moved < n and main.get_insertable_count(item) == 0 then
              res.visited = res.visited + 1
              close(job, "failed", "INVENTORY_FULL", string.format("Инвентарь полон на %s %s; собрано: %s",
                e.name, fmtpos(e.position), fmt_items(res.collected)))
              return true
            end
          end
        end
      end
    end
  end
  if prm.refill and roles.input then
    touched = true
    local moved = put(job, p, e, "input", prm.refill.item, prm.refill.n, true)
    res.input_added = res.input_added + moved
  end
  if prm.ammo and roles.ammo and e.type == "ammo-turret" then
    -- 0.7.0: top up the turret's ammo slot from the character's inventory (audited move; the inventory
    -- is reported as "turret_ammo", the engine's name for it)
    touched = true
    local moved = put(job, p, e, "ammo", prm.ammo.item, prm.ammo.n, true, "turret_ammo")
    res.ammo_added = res.ammo_added + moved
    res.turrets_served = res.turrets_served + 1
    if have(p, prm.ammo.item) == 0 and not job.out_of_ammo then
      job.out_of_ammo = true
      step(job, "патроны " .. prm.ammo.item .. " кончились в инвентаре")
    end
  end
  if touched then res.visited = res.visited + 1 end
  return false
end

local function service_done(job)
  local r = job.result
  return close(job, "done", nil, string.format("Обошёл %d объектов: топлива +%d, сырья +%d, патронов +%d (турелей %d), собрано: %s",
    r.visited, r.fuel_added, r.input_added, r.ammo_added, r.turrets_served, fmt_items(r.collected)))
end

RUN["macro.service"] = function(job, p, tick, child, wait)
  if wait == "walk" then
    local t = job.list[job.i]
    job.i = job.i + 1
    if not (t.e.valid and p.can_reach_entity(t.e)) then
      job.fails = job.fails + 1
      step(job, string.format("не дошёл до %s %s: %s", t.name, fmtpos(t.pos), child.reason or child.state))
      if job.fails >= MAX_FAILS then
        return close(job, "failed", "UNREACHABLE", string.format("Слишком много недоступных объектов (%d); обошёл %d",
          job.fails, job.result.visited))
      end
    elseif service_one(job, p, t.e) then
      return
    end
  end
  while job.i <= #job.list do
    local t = job.list[job.i]
    if not t.e.valid then
      step(job, "пропуск: " .. t.name .. " " .. fmtpos(t.pos) .. " исчез")
      job.i = job.i + 1
    elseif p.can_reach_entity(t.e) then
      if service_one(job, p, t.e) then return end
      job.i = job.i + 1
    else
      return walk_to(job, p, t.pos, SERVICE_TOL, "иду к " .. t.name .. " " .. fmtpos(t.pos))
    end
  end
  return service_done(job)
end
jobs.handlers["macro.service"] = handler

local function service_targets(p, args)
  local found, seen = {}, {}
  local function add(e)
    if e and e.valid and not SKIP_SERVICE[e.type] and e.force and e.force.name == p.force.name then
      local k = e.unit_number or key(e.position)
      if not seen[k] then
        seen[k] = true
        found[#found + 1] = e
      end
    end
  end
  if args.positions ~= nil then
    if type(args.positions) ~= "table" then U.fail("BAD_ARGS", "positions must be a list of {x,y}") end
    for _, pos in ipairs(args.positions) do
      local ok, e = pcall(E.target, {position = pos}, p)
      if ok then add(e) end
    end
  else
    local area = U.area(args.area)
    local w = area.right_bottom.x - area.left_top.x
    local h = area.right_bottom.y - area.left_top.y
    if w > 128 or h > 128 then U.fail("AREA_TOO_LARGE", "service area must be at most 128x128") end
    for _, e in ipairs(p.surface.find_entities_filtered{area = area, force = p.force}) do add(e) end
  end
  return found
end

OPS["macro.service"] = function(args)
  local p = U.player(args)
  if args.area == nil and args.positions == nil then U.fail("BAD_ARGS", "area or positions required") end
  local fuel = item_arg(args.fuel, "fuel", "per_entity")
  local refill = item_arg(args.refill_input, "refill_input", "per_entity")
  local ammo = item_arg(args.ammo, "ammo", "per_turret")
  if ammo and prototypes.item[ammo.item].type ~= "ammo" then
    U.fail("BAD_ARGS", "ammo.item must be an ammo item, got " .. ammo.item)
  end
  local collect
  if args.collect ~= nil then
    if type(args.collect) ~= "table" then U.fail("BAD_ARGS", "collect must be a list of item names") end
    collect = {}
    for _, it in ipairs(args.collect) do
      if type(it) ~= "string" or not prototypes.item[it] then U.fail("BAD_ARGS", "unknown item in collect: " .. tostring(it)) end
      collect[#collect + 1] = it
    end
  end
  if not (fuel or refill or ammo or (collect and #collect > 0)) then
    U.fail("BAD_ARGS", "nothing to do: give fuel, collect, refill_input or ammo")
  end
  local ents = service_targets(p, args)
  -- keep only entities with an inventory this service touches
  local list = {}
  for _, e in ipairs(ents) do
    local roles = E.inventories(e)
    if (fuel and roles.fuel) or (refill and roles.input) or (collect and (roles.output or roles.chest))
        or (ammo and roles.ammo and e.type == "ammo-turret") then
      list[#list + 1] = e
    end
  end
  -- short route: greedy nearest neighbour from the character
  local route, from, used = {}, p.position, {}
  for _ = 1, math.min(#list, MAX_SERVICE) do
    local bi, bd
    for i, e in ipairs(list) do
      if not used[i] then
        local d = U.dist(from, e.position)
        if not bd or d < bd then bi, bd = i, d end
      end
    end
    used[bi] = true
    local e = list[bi]
    route[#route + 1] = {e = e, pos = U.rpos(e.position), name = e.name}
    from = e.position
  end
  local job = new_macro("macro.service", p, {fuel = fuel, refill = refill, collect = collect, ammo = ammo}, args.timeout_ticks)
  job.list = route
  job.i = 1
  job.result = {visited = 0, fuel_added = 0, collected = {}, input_added = 0, ammo_added = 0, turrets_served = 0}
  if #list > MAX_SERVICE then step(job, "объектов " .. #list .. ", обойду ближайшие " .. MAX_SERVICE) end
  if #route == 0 then
    close(job, "failed", "NO_ENTITY", "В указанном месте нет своих объектов с нужными инвентарями")
    return jobs.view(job)
  end
  step(job, string.format("маршрут: %d объектов", #route))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.belt (0.6.0)

local BELT_BUILDS_PER_TICK = 8
local BELT_LOOKAHEAD = 7          -- walk to the tile this many ahead: the next ~15 tiles are then in reach
local BELT_MAX_REPLANS = 3
local BELT_TICKS_PER_TILE = 300
local BELT_MAX_LEN = 200
local BELT_REACH_MARGIN = 1.5
local BELT_NEAR_COST = 1.5        -- soft cost of a tile within avoid_radius of a building
local BELT_FRONT_COST = 25        -- the tile an existing belt flows into (we would feed on it)
local BELT_CALL_CAP = 30000       -- can_place_entity calls per plan
local BELT_PLACE_DIST = 6.5       -- the same, for the inserter link: stand this close
-- entity types that never block building a belt (the engine's own check still decides)
local BELT_IGNORE = {character = true, resource = true, ["item-entity"] = true, corpse = true,
                     ["highlight-box"] = true, ["smoke-with-trigger"] = true, fire = true, ["flying-text"] = true}
local BELTLIKE = {["transport-belt"] = true, ["underground-belt"] = true, splitter = true, loader = true,
                  ["loader-1x1"] = true, ["linked-belt"] = true}

local function tile_of(pos) return math.floor(pos.x), math.floor(pos.y) end
local function tkey(tx, ty) return tx .. "," .. ty end
local function tcenter(tx, ty) return {x = tx + 0.5, y = ty + 0.5} end

-- tiles covered by an entity's box (position +- half when the mock has no bounding_box)
local function entity_tiles(e)
  local x, y = e.position.x, e.position.y
  local x1, y1, x2, y2 = x - 0.5, y - 0.5, x + 0.5, y + 0.5
  local ok, bb = pcall(function() return e.bounding_box end)
  if ok and bb then
    local lt, rb = bb.left_top or bb[1], bb.right_bottom or bb[2]
    x1, y1, x2, y2 = lt.x or lt[1], lt.y or lt[2], rb.x or rb[1], rb.y or rb[2]
  elseif e.half then
    x1, y1, x2, y2 = x - e.half, y - e.half, x + e.half, y + e.half
  end
  return math.floor(x1 + 0.1), math.floor(y1 + 0.1), math.floor(x2 - 0.1), math.floor(y2 - 0.1)
end

local function belt_dir_index(e)
  local okd, d = pcall(function() return e.direction end)
  return okd and BELT.index_of(d) or nil
end

-- Scan the window around the endpoints once: occupied tiles, existing belts, own buildings.
local function belt_world(p, a, b, avoid)
  local pad = BELT.PAD + 2
  local x1, y1 = math.min(a.tx, b.tx) - pad, math.min(a.ty, b.ty) - pad
  local x2, y2 = math.max(a.tx, b.tx) + pad + 1, math.max(a.ty, b.ty) + pad + 1
  local world = {occ = {}, belts = {}, near = {}, front = {}, calls = 0}
  local list = p.surface.find_entities_filtered{area = {{x1, y1}, {x2, y2}}}
  local own = {}
  for _, e in ipairs(list) do
    if e.valid and not BELT_IGNORE[e.type] then
      local ax, ay, bx, by = entity_tiles(e)
      local beltlike = BELTLIKE[e.type]
      for tx = ax, bx do
        for ty = ay, by do
          local k = tkey(tx, ty)
          world.occ[k] = e
          if beltlike then
            world.belts[k] = e
            if e.type == "transport-belt" then
              local di = belt_dir_index(e)
              if di then world.front[tkey(tx + BELT.DX[di], ty + BELT.DY[di])] = true end
            end
          end
        end
      end
      if not beltlike and e.force and e.force.name == p.force.name and e.type ~= "entity-ghost" and avoid > 0 then
        own[#own + 1] = {ax, ay, bx, by}
      end
    end
  end
  if avoid > 0 then
    local r = math.floor(avoid)
    for i, box in ipairs(own) do
      if i > 3000 then break end
      for tx = box[1] - r, box[3] + r do
        for ty = box[2] - r, box[4] + r do
          world.near[tkey(tx, ty)] = BELT_NEAR_COST
        end
      end
    end
  end
  return world
end

-- planner callbacks over the world + the engine's can_place_entity (cached per tile)
local function belt_callbacks(p, prm, world, blocked)
  local cache = {}
  local function can_place(tx, ty)
    local k = tkey(tx, ty)
    local v = cache[k]
    if v ~= nil then return v end
    if world.calls >= BELT_CALL_CAP then cache[k] = false return false end
    world.calls = world.calls + 1
    local ok, res = pcall(p.surface.can_place_entity, {
      name = prm.belt, position = tcenter(tx, ty), direction = 0, force = p.force,
      build_check_type = defines.build_check_type.manual})
    v = ok and res == true
    cache[k] = v
    return v
  end
  local function free(tx, ty)
    local k = tkey(tx, ty)
    if world.occ[k] or blocked[k] then return false end
    return can_place(tx, ty)
  end
  local ends = {{prm.from.tx, prm.from.ty}, {prm.to.tx, prm.to.ty}}
  local function penalty(tx, ty)
    local k = tkey(tx, ty)
    local c = 0
    if world.front[k] then c = c + BELT_FRONT_COST end
    local n = world.near[k]
    if n then
      local exempt = false
      for _, e in ipairs(ends) do
        if math.abs(tx - e[1]) <= 2 and math.abs(ty - e[2]) <= 2 then exempt = true end
      end
      if not exempt then c = c + n end
    end
    return c
  end
  local function ug_axis(tx, ty)
    local e = world.belts[tkey(tx, ty)]
    if e and e.type == "underground-belt" then
      local di = belt_dir_index(e)
      if di then return (di == 1 or di == 3) and "v" or "h" end
    end
    return nil
  end
  return free, penalty, ug_axis, can_place
end

-- Plan from `from` (tile) to prm.to. Returns plan or (nil, code, msg_ru).
local function belt_plan(p, prm, from, start_fixed, blocked, have_ug_pairs)
  local world = belt_world(p, from, prm.to, prm.avoid)
  local free, penalty, ug_axis, can_place = belt_callbacks(p, prm, world, blocked)
  local join
  local tk = tkey(prm.to.tx, prm.to.ty)
  local target = world.occ[tk]
  if target then
    if target.type == "transport-belt" and belt_dir_index(target) then
      join = {dir = belt_dir_index(target), entity = target}
    else
      return nil, "TO_BLOCKED", string.format("Конец трассы (%d, %d) занят: %s", prm.to.tx, prm.to.ty, target.name)
    end
  elseif not can_place(prm.to.tx, prm.to.ty) or blocked[tk] then
    return nil, "TO_BLOCKED", string.format("Конец трассы (%d, %d) не подходит для ленты (вода/помеха)", prm.to.tx, prm.to.ty)
  end
  if not start_fixed then
    local fk = tkey(from.tx, from.ty)
    if world.occ[fk] then
      return nil, "START_BLOCKED", string.format("Начало трассы (%d, %d) занято: %s", from.tx, from.ty, world.occ[fk].name)
    elseif not can_place(from.tx, from.ty) or blocked[fk] then
      return nil, "START_BLOCKED", string.format("Начало трассы (%d, %d) не подходит для ленты (вода/помеха)", from.tx, from.ty)
    end
  end
  local function run(max_ug)
    return BELT.plan{from = from, to = prm.to, free = free, penalty = penalty, join = join, max_ug = max_ug,
      ug_axis = ug_axis, start_fixed = start_fixed, max_len = prm.max_len, default_dir = prm.default_dir}
  end
  local ug_dist = prm.ug_item and prm.ug_dist or 0
  local plan
  if have_ug_pairs > 0 then
    plan = run(ug_dist)
    if plan.ok and plan.pairs > have_ug_pairs then plan = run(0) end    -- not enough undergrounds: go around
  else
    plan = run(0)
  end
  if not plan.ok then
    if plan.reason == "NO_PATH" and have_ug_pairs == 0 and ug_dist >= 2 then
      local with = run(ug_dist)
      if with.ok then
        plan = with
        plan.need_ug = true
      end
    end
  end
  if not plan.ok then
    local why = {NO_PATH = "путь не найден", TOO_LONG = "путь длиннее max_len " .. prm.max_len,
                 BUDGET = "поиск пути не уложился в бюджет"}
    return nil, plan.reason == "BUDGET" and "NO_PATH" or plan.reason,
      string.format("Не проложил путь (%d, %d) → (%d, %d): %s", from.tx, from.ty, prm.to.tx, prm.to.ty,
        why[plan.reason] or plan.reason)
  end
  plan.join = join
  return plan
end

local function belt_needs(prm, nodes)
  local need = {}
  for _, n in ipairs(nodes) do
    local item = n.kind == "belt" and prm.belt or prm.ug_item
    need[item] = (need[item] or 0) + 1
  end
  return need
end

local function belt_queue(prm, nodes, skip_first)
  local q = {}
  for i, n in ipairs(nodes) do
    if not (skip_first and i == 1) then
      local span = 1
      if n.kind == "exit" and nodes[i - 1] then
        span = math.abs(n.tx - nodes[i - 1].tx) + math.abs(n.ty - nodes[i - 1].ty)
      end
      q[#q + 1] = {tx = n.tx, ty = n.ty, kind = n.kind, dir = n.dir, dir16 = BELT.dir16(n.dir), span = span,
                   pos = tcenter(n.tx, n.ty), name = n.kind == "belt" and prm.belt or prm.ug_item,
                   item = n.kind == "belt" and prm.belt or prm.ug_item}
    end
  end
  return q
end

local function belt_finish(job)
  local r, prm = job.result, job.params
  local text
  if r.undergrounds > 0 then
    text = string.format("Проложил ленту: %d тайлов, подземных пар %d, от (%d, %d) до (%d, %d)", r.path_len,
      r.undergrounds, r.start.x, r.start.y, r["end"].x, r["end"].y)
  else
    text = string.format("Проложил ленту: %d тайлов от (%d, %d) до (%d, %d)", r.path_len, r.start.x, r.start.y,
      r["end"].x, r["end"].y)
  end
  if r.joined then text = text .. string.format("; встала на ленту в (%d, %d)", r.joined.x, r.joined.y) end
  return close(job, "done", nil, text)
end

local function belt_replan(job, p, t, err)
  local prm = job.params
  job.replans = job.replans + 1
  job.result.replans = job.replans
  local prev = job.prev
  if job.replans > BELT_MAX_REPLANS or t.kind == "exit" or not prev or prev.kind ~= "belt"
      or not (job.last_entity and job.last_entity.valid) then
    return close(job, "failed", err.code, string.format("Не смог поставить %s в %s: %s; поставлено %d из %d",
      t.name, fmtpos(t.pos), err.msg or err.code, job.result.placed, job.total))
  end
  job.blocked[tkey(t.tx, t.ty)] = true
  step(job, string.format("тайл %s не встал (%s), ищу обход", fmtpos(t.pos), err.code))
  local have_pairs = prm.ug_item and math.floor(have(p, prm.ug_item) / 2) or 0
  local plan, code, msg = belt_plan(p, prm, {tx = prev.tx, ty = prev.ty}, true, job.blocked, have_pairs)
  if not plan then
    return close(job, "failed", code, msg .. string.format("; поставлено %d из %d", job.result.placed, job.total))
  end
  local first = plan.nodes[1]
  if first.dir ~= prev.dir then
    local okw = pcall(function() job.last_entity.direction = BELT.dir16(first.dir) end)
    if not okw then return close(job, "failed", "ROTATE_FAILED", "Не смог повернуть последнюю ленту для обхода") end
    prev.dir, prev.dir16 = first.dir, BELT.dir16(first.dir)
  end
  local rest = {}
  for i = 2, #plan.nodes do rest[#rest + 1] = plan.nodes[i] end
  local need = belt_needs(prm, rest)
  local miss = missing_from(p, need)
  if miss then
    job.result.missing = miss
    return close(job, "failed", "MISSING_ITEMS", "Для обхода не хватает: " .. fmt_items(miss))
  end
  job.queue = belt_queue(prm, plan.nodes, true)
  job.qi = 1
  job.cur = nil
  job.total = job.result.placed + #job.queue
  job.result.path_len = job.result.path_done + plan.len - 1
  local last = plan.nodes[#plan.nodes]
  job.result["end"] = {x = last.tx + 0.5, y = last.ty + 0.5}
  step(job, string.format("новый путь: ещё %d объектов", #job.queue))
end

RUN["macro.belt"] = function(job, p, tick, child, wait)
  local prm = job.params
  if job.cur and wait == "walk" and child.state ~= "done"
      and U.dist(p.position, job.cur.pos) > p.build_distance - BELT_REACH_MARGIN then
    job.walk_fails = (job.walk_fails or 0) + 1
    step(job, "не дошёл до трассы: " .. tostring(child.reason or child.state))
    if job.walk_fails >= 3 then
      return close(job, "failed", "UNREACHABLE", string.format("Не смог подойти к трассе у %s; поставлено %d из %d",
        fmtpos(job.cur.pos), job.result.placed, job.total))
    end
  end
  local builds = 0
  while builds < BELT_BUILDS_PER_TICK do
    local t = job.queue[job.qi]
    if not t then return belt_finish(job) end
    job.cur = t
    if U.dist(p.position, t.pos) > p.build_distance - BELT_REACH_MARGIN then
      t.walks = (t.walks or 0) + 1
      if t.walks > 3 then
        return close(job, "failed", "UNREACHABLE", string.format("Не смог подойти к %s; поставлено %d из %d",
          fmtpos(t.pos), job.result.placed, job.total))
      end
      local ahead = job.queue[math.min(job.qi + BELT_LOOKAHEAD, #job.queue)]
      return walk_to(job, p, ahead.pos, 1.0, "иду вдоль трассы к " .. fmtpos(ahead.pos))
    end
    local e, err = try_build(p, t.item, t.pos, t.dir16, true)
    if not e then
      if blocked_by_me(err, p, t.pos) and not t.aside then
        t.aside = true
        return step_aside(job, p, t.pos)
      end
      if err.code == "BLOCKED" or err.code == "CANNOT_BUILD" or err.code == "BUILD_NOT_FOUND" then
        belt_replan(job, p, t, err)
        if not ACTIVE[job.state] then return end
      else
        return close(job, "failed", err.code, string.format("Не смог поставить %s в %s: %s; поставлено %d из %d",
          t.name, fmtpos(t.pos), err.msg or err.code, job.result.placed, job.total))
      end
    else
      local res = job.result
      local okd, cur = pcall(function() return e.direction end)
      if t.kind == "belt" then
        if okd and cur ~= t.dir16 then
          local okw = pcall(function() e.direction = t.dir16 end)
          res.rotated_fix = (res.rotated_fix or 0) + (okw and 1 or 0)
        end
        job.last_entity = e
        res.belts = res.belts + 1
      else
        local want = t.kind == "entrance" and "input" or "output"
        local okt, ty = pcall(function() return e.belt_to_ground_type end)
        if okt and ty and ty ~= want then
          res.underground_mismatch = (res.underground_mismatch or 0) + 1
          return close(job, "failed", "UG_PAIRING", string.format(
            "Подземная лента в %s встала как %s вместо %s; поставлено %d из %d", fmtpos(t.pos), ty, want,
            res.placed + 1, job.total))
        end
        if t.kind == "exit" then res.undergrounds = res.undergrounds + 1 end
        job.last_entity = nil
      end
      res.placed = res.placed + 1
      res.path_done = res.path_done + t.span
      job.prev = t
      job.progress.placed = res.placed
      job.progress.total = job.total
      job.qi = job.qi + 1
      job.cur = nil
      builds = builds + 1
    end
  end
end
jobs.handlers["macro.belt"] = handler

OPS["macro.belt"] = function(args)
  local p = U.player(args)
  local from = U.pos(args.from, "from")
  local to = U.pos(args.to, "to")
  local belt = args.belt or "transport-belt"
  local proto = prototypes.item[belt]
  if not (proto and proto.place_result and proto.place_result.type == "transport-belt") then
    U.fail("BAD_ARGS", "belt must be a transport belt item, got " .. tostring(belt))
  end
  local max_len = math.floor(tonumber(args.max_len) or BELT_MAX_LEN)
  if max_len < 1 or max_len > BELT_MAX_LEN then U.fail("BAD_ARGS", "max_len must be 1.." .. BELT_MAX_LEN) end
  local avoid = tonumber(args.avoid_radius)
  if avoid == nil then avoid = 1 end
  if avoid < 0 or avoid > 6 then U.fail("BAD_ARGS", "avoid_radius must be 0..6") end
  if args.item ~= nil and not (type(args.item) == "string" and prototypes.item[args.item]) then
    U.fail("BAD_ARGS", "unknown item: " .. tostring(args.item))
  end
  local ug_item = belt:gsub("transport%-belt", "underground-belt")
  if not (prototypes.item[ug_item] and prototypes.item[ug_item].place_result) then ug_item = nil end
  local ug_dist = 5
  if ug_item then
    local okd, d = pcall(function() return prototypes.entity[prototypes.item[ug_item].place_result.name].max_underground_distance end)
    if okd and type(d) == "number" and d >= 2 then ug_dist = d end
  end
  local dd = args.direction ~= nil and BELT.index_of(U.direction(args.direction, 0)) or nil
  local ftx, fty = tile_of(from)
  local ttx, tty = tile_of(to)
  local prm = {from = {tx = ftx, ty = fty}, to = {tx = ttx, ty = tty}, belt = belt, ug_item = ug_item, ug_dist = ug_dist,
               max_len = max_len, avoid = avoid, default_dir = dd, item = args.item}
  local timeout = args.timeout_ticks or math.min(MAX_TIMEOUT, math.max(DEFAULT_TIMEOUT, max_len * BELT_TICKS_PER_TILE))
  local job = new_macro("macro.belt", p, prm, timeout)
  job.queue, job.qi, job.blocked, job.replans, job.total = {}, 1, {}, 0, 0
  job.result = {placed = 0, path_len = 0, path_done = 0, belts = 0, undergrounds = 0, replans = 0,
                start = {x = ftx + 0.5, y = fty + 0.5}, ["end"] = {x = ttx + 0.5, y = tty + 0.5}}
  local have_pairs = ug_item and math.floor(have(p, ug_item) / 2) or 0
  local plan, code, msg = belt_plan(p, prm, prm.from, false, job.blocked, have_pairs)
  if not plan then
    if code == "NO_PATH" then job.result.skipped_reason = msg end
    close(job, "failed", code, msg)
    return jobs.view(job)
  end
  local need = belt_needs(prm, plan.nodes)
  local miss = missing_from(p, need)
  job.result.need = need
  if miss then
    job.result.missing = miss
    close(job, "failed", "MISSING_ITEMS", "Не хватает в инвентаре: " .. fmt_items(miss))
    return jobs.view(job)
  end
  local last = plan.nodes[#plan.nodes]
  job.queue = belt_queue(prm, plan.nodes, false)
  job.total = #job.queue
  job.result.path_len = plan.len
  job.result.start = {x = plan.nodes[1].tx + 0.5, y = plan.nodes[1].ty + 0.5}
  job.result["end"] = {x = last.tx + 0.5, y = last.ty + 0.5}
  if plan.join then
    local je = plan.join.entity
    job.result.joined = {x = ttx + 0.5, y = tty + 0.5, dir = BELT.dir16(plan.join.dir)}
    if args.item then
      local warn = {}
      for li = 1, 2 do
        local okl, items = pcall(function() return je.get_transport_line(li).get_contents() end)
        if okl and type(items) == "table" then
          for _, it in ipairs(items) do
            if it.name ~= args.item then warn[#warn + 1] = it.name end
          end
        end
      end
      if #warn > 0 then
        job.result.warnings = {"на ленте, куда встаёт трасса, лежит другое: " .. table.concat(warn, ", ")}
      end
    end
  end
  step(job, string.format("старт: %d тайлов от (%d, %d) до (%d, %d), подземных пар %d%s", plan.len, ftx, fty, ttx, tty,
    plan.pairs, plan.join and ", встаёт на готовую ленту" or ""))
  return jobs.view(job)
end

---------------------------------------------------------------- macro.inserter_link (0.6.0)

-- A tile the engine allows AND nothing of ours or the map stands on.
local function tile_clear(p, name, tx, ty)
  local ok, can = pcall(p.surface.can_place_entity, {name = name, position = tcenter(tx, ty), direction = 0,
    force = p.force, build_check_type = defines.build_check_type.manual})
  if not (ok and can == true) then return false end
  for _, e in ipairs(p.surface.find_entities_filtered{area = {{tx + 0.05, ty + 0.05}, {tx + 0.95, ty + 0.95}}}) do
    if e.valid and not BELT_IGNORE[e.type] then return false end
  end
  return true
end

local function pos_in_box(e, pos)
  local ax, ay, bx, by = entity_tiles(e)
  local tx, ty = tile_of(pos)
  return tx >= ax and tx <= bx and ty >= ay and ty <= by
end

-- Inserter drop tile for a direction index (the inserter's pickup is the opposite tile).
local function link_spot(p, src, belt_tile, mode, ins_item)
  -- w: direction from the belt tile to the inserter tile, then on to the machine tile
  for w = 1, 4 do
    local ix, iy = belt_tile.tx + BELT.DX[w], belt_tile.ty + BELT.DY[w]
    local mx, my = ix + BELT.DX[w], iy + BELT.DY[w]
    if pos_in_box(src, tcenter(mx, my)) and tile_clear(p, ins_item, ix, iy) then
      -- drop direction: output = machine -> belt (towards the belt tile, opposite of w); input = belt -> machine (w)
      local drop = mode == "output" and (w + 1) % 4 + 1 or w
      return {ix = ix, iy = iy, mx = mx, my = my, drop = drop, w = w}
    end
  end
  return nil
end

local function pole_spot(p, ins_tile, avoid, pole_item)
  local poles = p.surface.find_entities_filtered{position = tcenter(ins_tile.tx, ins_tile.ty), radius = 12,
                                                 type = "electric-pole", force = p.force}
  local best, bs
  for dx = -2, 2 do
    for dy = -2, 2 do
      local tx, ty = ins_tile.tx + dx, ins_tile.ty + dy
      if not (dx == 0 and dy == 0) and not avoid[tkey(tx, ty)] and tile_clear(p, pole_item, tx, ty) then
        local score = math.abs(dx) + math.abs(dy)
        local near = math.huge
        for _, pl in ipairs(poles) do
          near = math.min(near, U.dist(pl.position, tcenter(tx, ty)))
        end
        if near ~= math.huge then score = score + (near <= 7 and -3 or near * 0.2) end
        if not bs or score < bs then best, bs = {tx = tx, ty = ty}, score end
      end
    end
  end
  return best
end

RUN["macro.inserter_link"] = function(job, p, tick, child, wait)
  local prm = job.params
  local pos = prm.ins_pos
  if wait == "walk" and child.state ~= "done" and U.dist(p.position, pos) > p.build_distance - 1 then
    return close(job, "failed", "UNREACHABLE", string.format("Не смог подойти к %s: %s", fmtpos(pos),
      child.reason or child.state))
  end
  if U.dist(p.position, pos) > p.build_distance - 1 and wait ~= "walk" then
    return walk_to(job, p, pos, BUILD_TOL, "иду к месту манипулятора " .. fmtpos(pos))
  end
  local res = job.result
  if not job.ins then
    local e, err = try_build(p, prm.ins_item, pos, prm.drop16, true)
    if not e then
      if blocked_by_me(err, p, pos) and not job.aside then
        job.aside = true
        return step_aside(job, p, pos)
      end
      return close(job, "failed", err.code, string.format("Не удалось поставить %s в %s: %s", prm.ins_item, fmtpos(pos),
        err.msg or err.code))
    end
    job.ins = e
    res.inserter = {unit_number = e.unit_number, position = U.rpos(e.position)}
    -- verify the direction with the engine's own drop position (the cursor convention of inserters differs)
    local okp, dp = pcall(function() return e.drop_position end)
    if okp and dp then
      local dtx, dty = tile_of(dp)
      if dtx ~= prm.drop_tile.tx or dty ~= prm.drop_tile.ty then
        local okw = pcall(function() e.direction = (e.direction + 8) % 16 end)
        res.rotated_fix = okw and 1 or 0
        local _, dp2 = pcall(function() return e.drop_position end)
        if dp2 then
          dtx, dty = tile_of(dp2)
          if dtx ~= prm.drop_tile.tx or dty ~= prm.drop_tile.ty then
            return close(job, "failed", "WRONG_DIRECTION", "Манипулятор встал не той стороной и не повернулся")
          end
        end
      end
    end
    local okt1, pu = pcall(function() return e.pickup_target end)
    local okt2, dr = pcall(function() return e.drop_target end)
    res.pickup = okt1 and pu and pu.name or nil
    res.drop = okt2 and dr and dr.name or nil
    step(job, string.format("поставил %s %s: берёт у %s, кладёт на %s", prm.ins_item, fmtpos(e.position),
      tostring(res.pickup or "ничего"), tostring(res.drop or "пустой тайл")))
  end
  local e = job.ins
  if not e.valid then return close(job, "failed", "ENTITY_GONE", "Поставленный манипулятор исчез") end
  local okn, net = pcall(function() return e.electric_network_id end)
  local needs_power = prm.pole_item and okn and net == nil and not prm.burner
  if needs_power and not job.pole_done then
    job.pole_done = true
    if have(p, prm.pole_item) < 1 then
      res.warnings = {"нет " .. prm.pole_item .. " в инвентаре: манипулятор без электричества"}
      step(job, "столба нет в инвентаре")
    else
      local avoid = {[tkey(prm.belt_tile.tx, prm.belt_tile.ty)] = true,
                     [tkey(prm.machine_tile.tx, prm.machine_tile.ty)] = true}
      local spot = pole_spot(p, prm.ins_tile, avoid, prm.pole_item)
      if not spot then
        res.warnings = {"нет места под столб рядом с манипулятором"}
      else
        local ppos = tcenter(spot.tx, spot.ty)
        if U.dist(p.position, ppos) > p.build_distance - 1 then
          job.pole_pos = ppos
          return walk_to(job, p, ppos, BUILD_TOL, "иду поставить столб " .. fmtpos(ppos))
        end
        job.pole_pos = ppos
      end
    end
  end
  if job.pole_pos and not job.pole then
    local pe, perr = try_build(p, prm.pole_item, job.pole_pos, 0, true)
    if pe then
      job.pole = pe
      res.pole = {position = U.rpos(pe.position)}
      step(job, "поставил столб " .. fmtpos(pe.position))
    else
      res.warnings = {"столб не встал: " .. tostring(perr.code)}
    end
  end
  local okn2, net2 = pcall(function() return e.electric_network_id end)
  res.powered = (not okn2) or net2 ~= nil
  return close(job, "done", nil, string.format("Связал %s и ленту (%d, %d) манипулятором в %s%s", prm.machine_name,
    prm.belt_tile.tx, prm.belt_tile.ty, fmtpos(e.position),
    res.pole and ", со столбом" or (res.powered and "" or ", БЕЗ питания")))
end
jobs.handlers["macro.inserter_link"] = handler

OPS["macro.inserter_link"] = function(args)
  local p = U.player(args)
  local mode = args.mode or "output"
  if mode ~= "output" and mode ~= "input" then U.fail("BAD_ARGS", "mode must be output|input") end
  local ins_item = args.inserter or "inserter"
  local ins_proto = prototypes.item[ins_item]
  if not (ins_proto and ins_proto.place_result and ins_proto.place_result.type == "inserter") then
    U.fail("BAD_ARGS", "inserter must be an inserter item, got " .. tostring(ins_item))
  end
  local pole_item = args.pole
  if pole_item == nil then pole_item = "small-electric-pole" end
  if pole_item == false or not prototypes.item[pole_item or ""] then pole_item = nil end
  local src = E.target({position = U.pos(args.from_entity, "from_entity")}, p)
  local bpos = U.pos(args.to, "to")
  local btx, bty = tile_of(bpos)
  local job = new_macro("macro.inserter_link", p, {}, args.timeout_ticks)
  job.result = {mode = mode}
  local spot = link_spot(p, src, {tx = btx, ty = bty}, mode, ins_item)
  if not spot then
    close(job, "failed", "NO_SPOT", string.format(
      "Нет места под манипулятор между %s %s и тайлом ленты (%d, %d)", src.name, fmtpos(src.position), btx, bty))
    return jobs.view(job)
  end
  local miss = missing_from(p, {[ins_item] = 1})
  if miss then
    job.result.missing = miss
    close(job, "failed", "MISSING_ITEMS", "Не хватает в инвентаре: " .. fmt_items(miss))
    return jobs.view(job)
  end
  local prm = job.params
  prm.ins_item, prm.pole_item = ins_item, pole_item
  prm.ins_pos = tcenter(spot.ix, spot.iy)
  prm.ins_tile = {tx = spot.ix, ty = spot.iy}
  prm.belt_tile = {tx = btx, ty = bty}
  prm.machine_tile = {tx = spot.mx, ty = spot.my}
  prm.drop16 = BELT.dir16(spot.drop)
  prm.drop_tile = mode == "output" and {tx = btx, ty = bty} or {tx = spot.mx, ty = spot.my}
  prm.machine_name = src.name
  local okb, bp = pcall(function() return ins_proto.place_result.burner_prototype end)
  prm.burner = okb and bp ~= nil
  step(job, string.format("манипулятор в (%d, %d): %s", spot.ix, spot.iy,
    mode == "output" and "из машины на ленту" or "с ленты в машину"))
  return jobs.view(job)
end

---------------------------------------------------------------- base.summary (read-only)

local OK_STATUS = {working = true, normal = true, fully_charged = true, charging = true, discharging = true,
                   waiting_for_source_items = true}
local INV_TYPES = {furnace = true, ["mining-drill"] = true, boiler = true, container = true,
                   ["logistic-container"] = true, ["assembling-machine"] = true, lab = true, inserter = true,
                   reactor = true, ["burner-generator"] = true, ["ammo-turret"] = true}
local SUMMARY_LIMIT = 4000

OPS["base.summary"] = function(args)
  local okp, pl = pcall(U.player, args)
  local p = okp and pl or nil
  local surf = p and p.surface or game.get_surface("nauvis")
  surf = E.surface_arg(args, surf)
  local force = p and p.force or game.forces["player"]
  local center = args.position ~= nil and U.pos(args.position) or (p and p.position) or {x = 0, y = 0}
  local radius = math.max(1, math.min(128, tonumber(args.radius) or 32))
  local fuel_low = tonumber(args.fuel_low) or 5
  local ammo_low_thr = tonumber(args.ammo_low) or 10
  local ammo_low = {}
  local filter = {position = center, radius = radius, force = force, limit = SUMMARY_LIMIT}
  if args.types ~= nil then   -- 0.7.0: restrict to entity types (the daemon asks for {"ammo-turret"} only)
    if type(args.types) ~= "table" or #args.types == 0 then U.fail("BAD_ARGS", "types must be a non-empty list of entity types") end
    filter.type = args.types
  end
  local found = surf.find_entities_filtered(filter)
  local by_name, statuses = {}, {}
  local bad, low = {}, {}
  local chests, outputs = {}, {}
  local ghosts, total = 0, 0
  for _, e in ipairs(found) do
    if e.type == "entity-ghost" or e.type == "tile-ghost" then
      ghosts = ghosts + 1
    elseif e.type ~= "character" then
      total = total + 1
      by_name[e.name] = (by_name[e.name] or 0) + 1
      local s = E.status_name(e)
      if s then
        statuses[e.name] = statuses[e.name] or {}
        statuses[e.name][s] = (statuses[e.name][s] or 0) + 1
        if not OK_STATUS[s] then
          bad[#bad + 1] = {name = e.name, status = s, position = U.rpos(e.position), d = U.dist(e.position, center)}
        end
      end
      if INV_TYPES[e.type] then
        local roles = E.inventories(e)
        if roles.fuel then
          local n = 0
          for _, it in ipairs(roles.fuel.get_contents()) do n = n + it.count end
          if n < fuel_low then
            low[#low + 1] = {name = e.name, position = U.rpos(e.position), fuel = n, status = s}
          end
        end
        if e.type == "ammo-turret" then
          local n = 0
          if roles.ammo then
            for _, it in ipairs(roles.ammo.get_contents()) do n = n + it.count end
          end
          if n < ammo_low_thr then
            ammo_low[#ammo_low + 1] = {name = e.name, position = U.rpos(e.position), ammo = n}
          end
        end
        for role, acc in pairs({chest = chests, output = outputs}) do
          local inv = roles[role]
          if inv then
            for _, it in ipairs(inv.get_contents()) do acc[it.name] = (acc[it.name] or 0) + it.count end
          end
        end
      end
    end
  end
  table.sort(bad, function(a, b) return a.d < b.d end)
  local bad_out = {}
  for i = 1, math.min(15, #bad) do
    local b = bad[i]
    bad_out[i] = {name = b.name, status = b.status, position = b.position}
  end
  table.sort(low, function(a, b) return a.fuel < b.fuel end)
  local low_out = {}
  for i = 1, math.min(15, #low) do low_out[i] = low[i] end
  table.sort(ammo_low, function(a, b) return a.ammo < b.ammo end)
  local ammo_low_out = {}
  for i = 1, math.min(20, #ammo_low) do ammo_low_out[i] = ammo_low[i] end
  local counts = {}
  for name, n in pairs(by_name) do counts[#counts + 1] = {name = name, n = n, status = statuses[name]} end
  table.sort(counts, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.name < b.name end)
  while #counts > 40 do table.remove(counts) end
  local unconnected, unconnected_total, unconnected_err
  do
    local okc, ul, ut = pcall(CONNECT.analyze, surf, force, found, st.get().hand_fed)
    if okc then unconnected, unconnected_total = ul, ut else unconnected_err = tostring(ul):sub(1, 200) end
  end
  local player
  if p then
    local inv = main_inv(p)
    local items = {}
    for _, it in ipairs(U.inv_top(inv, 20)) do items[it.name] = (items[it.name] or 0) + it.n end
    player = {position = U.rpos(p.position), inventory = items, free_slots = inv and inv.count_empty_stacks() or nil,
              crafting_queue = p.crafting_queue_size}
  end
  return {center = U.rpos(center), radius = radius, total = total, truncated = #found >= SUMMARY_LIMIT, ghosts = ghosts,
          entities = counts, not_working = bad_out, not_working_total = #bad, fuel_low = low_out,
          fuel_low_total = #low, fuel_low_threshold = fuel_low,
          ammo_low = ammo_low_out, ammo_low_total = #ammo_low, ammo_low_threshold = ammo_low_thr, stored = {chests = chests, outputs = outputs},
          unconnected = unconnected, unconnected_total = unconnected_total, unconnected_error = unconnected_err,
          player = player}
end

return M
