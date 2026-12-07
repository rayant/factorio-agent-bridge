-- In-game panel under the minimap (0.8.3, owner 2026-12-07: «список задач, которые делает игрок,
-- под картой»). Shows what the character does right now (from the mod's own jobs, refreshed every
-- second) and the room's lines the server sends with ui.tasks (agents' tasks, queue, background
-- work). Display only: no world change.
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")

local M = {}
local FRAME = "ab_tasks"
local WIDTH = 320
local MAX_LINES = 14
local MAX_LEN = 140

local KIND_RU = {
  ["macro.gather"] = "добыча", ["macro.craft"] = "крафт", ["macro.place"] = "стройка",
  ["macro.drill_line"] = "буры", ["macro.belt"] = "лента", ["macro.service"] = "обслуживание",
  ["macro.blueprint"] = "чертёж", ["macro.inserter_link"] = "манипулятор",
  walk = "идёт", mine = "добывает", craft = "крафт",
}

local function ui_store()
  local s = st.get()
  s.ui = s.ui or {}
  return s.ui
end

local function clip(t)
  t = tostring(t or "")
  if #t > MAX_LEN then t = t:sub(1, MAX_LEN - 1) .. "…" end
  return t
end

-- What the character itself is doing: its running non-parallel job and its crafting queue.
local function now_lines(p)
  local out = {}
  local best
  for _, job in pairs(st.get().jobs) do
    if (job.state == "running" or job.state == "queued") and job.player_index == p.index and not job.parent then
      if not job.parallel and (not best or job.id > best.id) then best = job end
    end
  end
  if best then
    local last = best.steps and best.steps[#best.steps]
    out[#out + 1] = "Сейчас: " .. (KIND_RU[best.kind] or best.kind) .. (last and (": " .. last) or "")
  else
    out[#out + 1] = "Сейчас: свободен"
  end
  local q = p.crafting_queue
  if q and #q > 0 then
    local parts = {}
    for i, it in ipairs(q) do
      if i > 3 then parts[#parts + 1] = "…" break end
      parts[#parts + 1] = it.recipe .. " ×" .. it.count
    end
    out[#out + 1] = "Крафт: " .. table.concat(parts, ", ")
  end
  return out
end

local function frame_for(p)
  local f = p.gui.screen[FRAME]
  if f and f.valid then return f end
  f = p.gui.screen.add{type = "frame", name = FRAME, direction = "vertical", caption = "Агенты"}
  f.style.width = WIDTH
  -- right edge, below the minimap; the player may drag it elsewhere and it stays there
  local scale = p.display_scale or 1
  local res = p.display_resolution or {width = 1920, height = 1080}
  f.location = {x = math.max(0, res.width - math.floor((WIDTH + 12) * scale)), y = math.floor(300 * scale)}
  local inner = f.add{type = "flow", name = "body", direction = "vertical"}
  inner.style.vertical_spacing = 2
  return f
end

local function render(p)
  local lines = now_lines(p)
  local srv = ui_store()[p.name]
  if srv and srv.lines then
    for _, l in ipairs(srv.lines) do lines[#lines + 1] = l end
  end
  local f = frame_for(p)
  local body = f.body
  local key = table.concat(lines, "\n")
  if f.tags and f.tags.key == key then return end
  body.clear()
  for _, l in ipairs(lines) do
    local lab = body.add{type = "label", caption = l}
    lab.style.single_line = false
    lab.style.maximal_width = WIDTH - 24
    if l:sub(1, 1) == "#" then lab.caption = l:sub(2); lab.style.font = "default-bold" end
  end
  f.tags = {key = key}
end

function M.on_second()
  for _, p in pairs(game.connected_players) do
    if p.character then
      local ok, err = pcall(render, p)
      if not ok and not M.err_logged then
        M.err_logged = true  -- once per session: a broken panel must not flood the event ring
        st.push_event("error", {where = "ui.render", msg = tostring(err)})
      end
    end
  end
end

-- ui.tasks {player, lines: [string]}: the server's lines for this player's panel.
function M.set(args)
  local p = U.player(args)
  if type(args.lines) ~= "table" then U.fail("BAD_ARGS", "lines must be a list of strings") end
  local lines = {}
  for i, l in ipairs(args.lines) do
    if i > MAX_LINES then break end
    lines[#lines + 1] = clip(l)
  end
  ui_store()[p.name] = {lines = lines, tick = game.tick}
  render(p)
  return {lines = #lines}
end

return M
