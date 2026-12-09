-- Tick-driven character jobs: walk, mine, craft.
-- A job advances only inside on_tick, i.e. only while the game is ticking
-- (so it pauses with tick_paused and advances with ticks_to_run / clock.run).
--
-- Walk (0.3.0): by default the route comes from LuaSurface.request_path (the unit pathfinder,
-- run with the character's collision box/mask). The answer arrives in
-- on_script_path_request_finished, possibly several ticks later; until then the job is
-- "queued". The character then follows the waypoints with walking_state, one tick at a time.
-- When it makes no progress for two 60-tick windows it re-requests a path once from where it
-- stands; a second stall ends the job as "stuck". No path at all -> "no_path".
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")

local M = {}

local STUCK_WINDOW = 60      -- ticks between stuck checks
local STUCK_CHECKS = 2       -- consecutive windows without progress -> STUCK
local WALK_MIN_PROGRESS = 0.1 -- tiles of route progress per window that count as "moving"
local WAYPOINT_REACHED = 0.35 -- tiles; intermediate waypoints
local MAX_REPATHS = 1        -- re-request a path once when stuck
local RETRY_LATER_TICKS = 10 -- pathfinder busy (try_again_later): ask again after this
local MOVING_KINDS = {walk = true, mine = true}
local ACTIVE = {running = true, queued = true}
M.ACTIVE = ACTIVE

local function stop_character(p)
  if not (p and p.valid and p.character) then return end
  p.walking_state = {walking = false, direction = defines.direction.north}
  p.mining_state = {mining = false}
end

local function finish(job, state, reason)
  job.state = state
  job.reason = reason
  job.ended_tick = game.tick
  if job.path_id then
    st.get().path_req[job.path_id] = nil
    job.path_id = nil
  end
  -- A macro (0.4.0) owns at most one active child job (walk/mine/craft): end it too.
  if job.child_id then
    local child = st.get().jobs[job.child_id]
    job.child_id = nil
    if child and ACTIVE[child.state] then finish(child, "cancelled", "parent") end
  end
  if job.macro and not job.summary_ru then
    job.summary_ru = state == "cancelled" and ("Макрос отменён (" .. tostring(reason) .. ")")
      or ("Макрос завершён: " .. state .. (reason and (" (" .. tostring(reason) .. ")") or ""))
  end
  st.push_event("job." .. state, {job = job.id, kind = job.kind, reason = reason, progress = job.progress,
                                  parent = job.parent, summary_ru = job.summary_ru})
  if MOVING_KINDS[job.kind] then stop_character(U.actor(game.get_player(job.player_index))) end
end
M.finish = finish

local function prune()
  local s = st.get()
  local finished = {}
  for id, job in pairs(s.jobs) do
    if not ACTIVE[job.state] then finished[#finished + 1] = id end
  end
  if #finished <= st.FINISHED_JOBS_KEEP then return end
  table.sort(finished)
  for i = 1, #finished - st.FINISHED_JOBS_KEEP do s.jobs[finished[i]] = nil end
end

-- Create a job; walk/mine cancel any other active walk/mine of the same player.
function M.create(kind, p, params)
  local s = st.get()
  if params and params.macro and not params.parallel then
    -- one macro per player: a new macro supersedes the running one (and its child job).
    -- 0.8.3: hand crafting runs from the backpack in parallel (owner 2026-12-07): a craft macro
    -- neither supersedes nor is superseded.
    for _, job in pairs(s.jobs) do
      if ACTIVE[job.state] and job.player_index == p.index and job.macro and not job.parallel then
        finish(job, "cancelled", "superseded")
      end
    end
  end
  if MOVING_KINDS[kind] then
    for _, job in pairs(s.jobs) do
      if ACTIVE[job.state] and job.player_index == p.index and MOVING_KINDS[job.kind] then
        finish(job, "cancelled", "superseded")
      end
    end
  end
  s.job_seq = s.job_seq + 1
  local job = {
    id = s.job_seq, kind = kind, player_index = p.index, state = "running",
    started_tick = game.tick, params = params, progress = {},
    check_tick = game.tick, check_pos = U.rpos(p.position), idle_checks = 0,
  }
  if params and params.macro then
    job.macro = true
    params.macro = nil
  end
  if kind == "craft" or (params and params.parallel) then job.parallel = true end
  s.jobs[job.id] = job
  st.push_event("job.started", {job = job.id, kind = kind})
  prune()
  return job
end

function M.cancel(id)
  local job = st.get().jobs[id]
  if not job then U.fail("NO_JOB", "job not found: " .. tostring(id)) end
  if ACTIVE[job.state] then finish(job, "cancelled", "by request") end
  return job
end

function M.view(job)
  local v = {
    job = job.id, kind = job.kind, state = job.state, reason = job.reason,
    started_tick = job.started_tick, ended_tick = job.ended_tick, progress = job.progress,
  }
  if job.parent then v.parent = job.parent end
  -- 0.8.3: whose character runs it (the server's idle autopilot lists jobs per player)
  local pl = job.player_index and game.get_player(job.player_index)
  if pl then v.player = pl.name end
  if job.parallel then v.parallel = true end
  if job.macro then
    v.summary_ru = job.summary_ru
    v.steps = job.steps
    v.result = job.result
    v.child = job.child_id
  end
  return v
end

-- Generic stuck detector: `marker` is any number that grows while progress happens.
local function stuck_check(job, marker, tick, min_delta)
  if tick - job.check_tick < STUCK_WINDOW then return false end
  if job.check_marker ~= nil and marker - job.check_marker < (min_delta or 1e-3) then
    job.idle_checks = job.idle_checks + 1
  else
    job.idle_checks = 0
  end
  job.check_marker = marker
  job.check_tick = tick
  return job.idle_checks >= STUCK_CHECKS
end

local function reset_stuck(job, tick)
  job.idle_checks = 0
  job.check_marker = nil
  job.check_tick = tick
  job.best = nil
end

local function timed_out(job, tick)
  return tick - job.started_tick > job.params.timeout
end

---------------------------------------------------------------- walk

-- Ask the engine's pathfinder for a route from the character to the goal.
local PATH_PAD = 0.1          -- bbox padding for the pathfinder (keeps 8-way steering off corners)

local function request_path(job, p)
  local s = st.get()
  local ch = p.character
  local proto = ch.prototype
  local box = proto.collision_box
  -- A little padding keeps the 8-way steering clear of corners. A character pressed against an
  -- obstacle (the crash-site wreck) collides with its own padded start box, so after "no path"
  -- the request is repeated once without padding (job.nopad).
  local pad = job.nopad and 0 or PATH_PAD
  local lt = box.left_top or box[1]
  local rb = box.right_bottom or box[2]
  local bbox = {{(lt.x or lt[1]) - pad, (lt.y or lt[2]) - pad}, {(rb.x or rb[1]) + pad, (rb.y or rb[2]) + pad}}
  local id = p.surface.request_path{
    bounding_box = bbox,
    collision_mask = proto.collision_mask,
    start = p.position,
    goal = job.params.to,
    force = p.force,
    radius = math.max(0.5, job.params.tol),
    entity_to_ignore = ch,
    can_open_gates = true,
    pathfind_flags = {cache = false, prefer_straight_paths = true, no_break = true},
  }
  if job.path_id then s.path_req[job.path_id] = nil end
  job.path_id = id
  job.path_requests = (job.path_requests or 0) + 1
  job.retry_tick = nil
  s.path_req[id] = job.id
  job.state = "queued"
  job.waypoints = nil
  job.progress.path_requests = job.path_requests
  stop_character(p)
end
M.request_path = request_path

-- Start a walk job (called by act.walk). pathfind=false walks a straight line.
function M.start_walk(p, params)
  local job = M.create("walk", p, params)
  if params.pathfind then
    request_path(job, p)
  else
    job.waypoints = {{x = params.to.x, y = params.to.y}}
    job.wp = 1
  end
  return job
end

-- on_script_path_request_finished{id, path?, try_again_later}
function M.on_path_finished(event)
  local s = st.get()
  local jid = s.path_req[event.id]
  if not jid then return end
  s.path_req[event.id] = nil
  local job = s.jobs[jid]
  if not (job and job.state == "queued" and job.path_id == event.id) then return end
  job.path_id = nil
  if event.try_again_later then
    job.retry_tick = event.tick + RETRY_LATER_TICKS
    job.progress.path = "retry_later"
    return
  end
  local path = event.path
  if not path or #path == 0 then
    if not job.nopad then
      local p = U.actor(game.get_player(job.player_index))
      if p and p.valid and p.character then
        job.nopad = true
        job.progress.path = "retry_unpadded"
        return request_path(job, p)
      end
    end
    job.progress.path = "none"
    return finish(job, "no_path", "NO_PATH")
  end
  local wps = {}
  for i, w in ipairs(path) do
    local pos = w.position or w
    wps[i] = {x = pos.x, y = pos.y}
  end
  -- Always end exactly at the goal (the pathfinder stops within `radius` of it).
  local last = wps[#wps]
  local to = job.params.to
  if U.dist(last, to) > 0.05 then wps[#wps + 1] = {x = to.x, y = to.y} end
  job.waypoints = wps
  job.wp = 1
  job.state = "running"
  job.progress.path = "found"
  job.progress.path_len = #wps
  reset_stuck(job, event.tick)
end

local function route_left(job, pos)
  -- remaining length along the route: to the current waypoint, then waypoint to waypoint
  local wps = job.waypoints
  local total = U.dist(pos, wps[job.wp])
  for i = job.wp + 1, #wps do total = total + U.dist(wps[i - 1], wps[i]) end
  return total
end

local handlers = {}
M.handlers = handlers   -- ab_macro registers "macro.*" handlers here (0.4.0)

function handlers.walk(job, p, tick)
  local to = job.params.to
  local pos = p.position
  local d = U.dist(pos, to)
  job.progress.pos = U.rpos(pos)
  job.progress.dist = U.round(d, 2)
  job.progress.ticks = tick - job.started_tick
  if d <= job.params.tol then return finish(job, "done") end
  if timed_out(job, tick) then return finish(job, "timeout") end
  if job.state == "queued" then
    job.progress.waypoints_left = nil
    if job.retry_tick and tick >= job.retry_tick then request_path(job, p) end
    return
  end
  local wps = job.waypoints
  -- advance past every waypoint already reached
  while job.wp < #wps and U.dist(pos, wps[job.wp]) <= WAYPOINT_REACHED do job.wp = job.wp + 1 end
  job.progress.waypoints_left = #wps - job.wp + 1
  -- progress marker: the best (shortest) remaining route length seen so far
  local left = route_left(job, pos)
  job.best = math.min(job.best or left, left)
  if stuck_check(job, -job.best, tick, WALK_MIN_PROGRESS) then
    if job.params.pathfind and (job.repaths or 0) < MAX_REPATHS then
      job.repaths = (job.repaths or 0) + 1
      job.progress.repaths = job.repaths
      reset_stuck(job, tick)
      return request_path(job, p)
    end
    return finish(job, "stuck", "STUCK")
  end
  local target = wps[job.wp]
  p.walking_state = {walking = true, direction = U.dir8(target.x - pos.x, target.y - pos.y)}
end

---------------------------------------------------------------- mine

-- Resources are mined from resource_reach_distance (2.7 for the vanilla character), every
-- other entity from the normal reach (can_reach_entity).
function M.in_reach(p, e)
  if e.type == "resource" then
    local reach = (p.resource_reach_distance or 2.7) + 0.3
    return U.dist(p.position, e.position) <= reach, reach
  end
  return p.can_reach_entity(e), p.reach_distance
end

local function select_target(p, e)
  local ok = pcall(function() p.selected = e end)
  if not ok or p.selected ~= e then p.update_selected_entity(e.position) end
end

function handlers.mine(job, p, tick)
  local e = job.entity
  job.progress.mined = job.mined or 0
  job.progress.ticks = tick - job.started_tick
  if not (e and e.valid) then
    if (job.mined or 0) > 0 then return finish(job, "done", "entity gone") end
    return finish(job, "failed", "ENTITY_GONE")
  end
  if (job.mined or 0) >= job.params.count then return finish(job, "done") end
  if timed_out(job, tick) then return finish(job, "timeout") end
  if not M.in_reach(p, e) then return finish(job, "failed", "NOT_IN_REACH") end
  local progress = p.character_mining_progress or 0
  job.progress.mining_progress = U.round(progress, 3)
  if e.type == "resource" then job.progress.amount = e.amount end
  if e.type == "resource" then
    if stuck_check(job, (job.mined or 0) + progress, tick) then return finish(job, "stuck", "STUCK") end
  else
    -- 0.8.3: a rock or tree yields only when it breaks and its swing is not reported as
    -- character_mining_progress, so the progress check called boulders STUCK mid-swing (live
    -- 2026-12-07: "подолбил и всё"). Allow twice its full hand-mining time instead.
    if not job.swing_limit then
      local ok, mt = pcall(function() return e.prototype.mineable_properties.mining_time end)
      job.swing_time = math.ceil((ok and mt or 2) / 0.5 * 60)  -- hand mining speed 0.5
      job.swing_limit = math.min(3600, job.swing_time * 2 + 120)
      job.swing_from = tick
    end
    -- 0.8.4 (live 2026-12-08, multiplayer host): the scripted swing never lands on a building there
    -- (the selection follows the host's real cursor), so the job was STUCK and a backwards inserter
    -- could not be taken down. Once a full hand-mining time has passed in reach, mine it the way a
    -- player does: LuaPlayer.mine_entity moves its items into the inventory and raises the usual events.
    if tick - job.swing_from >= job.swing_time + 30 then
      local okm, mined = pcall(function() return p.mine_entity(e) end)
      if okm and mined then
        if (job.mined or 0) == 0 then job.mined = 1 end
        return finish(job, "done", "mined")
      end
    end
    if tick - job.swing_from > job.swing_limit then return finish(job, "stuck", "STUCK") end
  end
  select_target(p, e)
  p.mining_state = {mining = true, position = e.position}
end

---------------------------------------------------------------- craft

function handlers.craft(job, p, tick)
  job.progress.crafted = job.crafted or 0
  job.progress.queue = p.crafting_queue_size
  job.progress.ticks = tick - job.started_tick
  if (job.crafted or 0) >= job.params.started then return finish(job, "done") end
  if p.crafting_queue_size == 0 then return finish(job, "done", "queue empty") end
  if timed_out(job, tick) then return finish(job, "timeout") end
end

function M.on_tick(tick)
  local s = st.get()
  -- Snapshot the active ids first: handlers create (macros) and prune jobs, and adding keys
  -- to a table while pairs() walks it is undefined in Lua. A job created now runs next tick.
  local ids = {}
  for id, job in pairs(s.jobs) do
    if ACTIVE[job.state] then ids[#ids + 1] = id end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local job = s.jobs[id]
    if job and ACTIVE[job.state] then
      local p = U.actor(game.get_player(job.player_index))  -- 0.9.0: offline players' characters too
      if not (p and p.valid and p.character) then
        finish(job, "failed", "NO_CHARACTER")
      else
        -- One job's Lua error must end that job (not repeat every tick until a macro timeout,
        -- flooding the event ring and starving the jobs sorted after it).
        local ok, err = pcall(handlers[job.kind], job, p, tick)
        if not ok then
          st.push_event("error", {where = "job." .. tostring(job.kind), job = id, msg = tostring(err)})
          if ACTIVE[job.state] then
            if job.macro then job.summary_ru = "Макрос остановлен из-за ошибки в моде: " .. tostring(err):sub(1, 200) end
            pcall(finish, job, "failed", "LUA_ERROR")
          end
        end
      end
    end
  end
end

-- Event hooks that feed progress counters.
function M.on_player_mined_item(event)
  local s = st.get()
  for _, job in pairs(s.jobs) do
    if job.state == "running" and job.kind == "mine" and job.player_index == event.player_index then
      local n = event.item_stack.count or 1
      job.mined = (job.mined or 0) + n
      local name = event.item_stack.name
      if name then
        job.items = job.items or {}
        job.items[name] = (job.items[name] or 0) + n
        job.progress.items = job.items
      end
    end
  end
end

function M.on_player_crafted_item(event)
  local s = st.get()
  local rname = event.recipe and event.recipe.valid and event.recipe.name
  for _, job in pairs(s.jobs) do
    if job.state == "running" and job.kind == "craft" and job.player_index == event.player_index
        and job.params.recipe == rname then
      job.crafted = (job.crafted or 0) + 1
    end
  end
end

return M
