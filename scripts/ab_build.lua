-- Building from the character's inventory (0.4.0: shared by act.build and the macros).
-- The item goes inventory -> cursor -> world (transfer_stack, build_from_cursor, clear_cursor);
-- nothing is created. Raises U.fail(code, msg) on refusal.
local st = require("scripts.ab_state")
local U = require("scripts.ab_util")

local B = {}

-- Why can_build_from_cursor said no: entity collision vs. a mining drill without ore.
-- Returns (code, human-readable detail).
function B.diagnosis(p, place, pos, dir)
  local surf = p.surface
  local ok_place, placeable = pcall(surf.can_place_entity, {
    name = place.name, position = pos, direction = dir, force = p.force,
    build_check_type = defines.build_check_type.manual,
  })
  -- (0.3.0 printed "error" for a plain false here: `ok and false or "error"`; fixed in 0.4.0)
  local parts = {"can_place_entity(manual)=" .. (ok_place and tostring(placeable) or ("error: " .. tostring(placeable)))}
  if place.type == "mining-drill" then
    local r = place.mining_drill_radius or 1
    local cats = place.resource_categories or {}
    local n = 0
    for _, e in ipairs(surf.find_entities_filtered{
        area = {{pos.x - r, pos.y - r}, {pos.x + r, pos.y + r}}, type = "resource"}) do
      local cat = e.prototype.resource_category
      if cat == nil or cats[cat] then n = n + 1 end
    end
    parts[#parts + 1] = "minable_resources_in_area=" .. n
    if n == 0 and ok_place and placeable then return "NO_RESOURCES", table.concat(parts, ", ") end
  end
  if ok_place and not placeable then return "BLOCKED", table.concat(parts, ", ") end
  return "CANNOT_BUILD", table.concat(parts, ", ")
end

-- Entity prototype placed by `item` (or U.fail).
function B.place_result(item)
  if type(item) ~= "string" or not prototypes.item[item] then U.fail("BAD_ARGS", "unknown item: " .. tostring(item)) end
  local place = prototypes.item[item].place_result
  if not place then U.fail("NOT_PLACEABLE", item .. " has no place_result") end
  return place
end

-- Build `item` at `requested` facing `dir`. Returns (result table, built LuaEntity).
-- exact=true (0.5.0, blueprint placement): the position already comes from a blueprint and is
-- used as given; the engine's own check then decides (no snapping that could move it).
function B.build(p, item, requested, dir, exact)
  local place = B.place_result(item)
  -- Snap to the entity grid: odd tile size -> tile centre (n + 0.5), even -> tile border (n).
  -- Non-square entities swap width/height when rotated east/west.
  local pos = exact and {x = requested.x, y = requested.y}
    or U.snap(requested, place.tile_width, place.tile_height, dir)
  local reach = U.dist(p.position, pos)
  if reach > p.build_distance then
    U.fail("NOT_IN_REACH", string.format("distance %.1f > build_distance %.1f", reach, p.build_distance))
  end
  local inv = p.get_main_inventory()
  if not inv then U.fail("NO_CHARACTER", "player has no main inventory") end
  local src = inv.find_item_stack(item)
  if not src then U.fail("MISSING_ITEM", "no " .. item .. " in main inventory") end
  local cursor = p.cursor_stack
  if not cursor then U.fail("NO_CURSOR", "player has no cursor stack") end
  if cursor.valid_for_read then p.clear_cursor() end
  if cursor.valid_for_read then U.fail("CURSOR_BUSY", "could not clear cursor") end
  -- move the real stack from the inventory into the hand (no items are created)
  if not cursor.transfer_stack(src) and not cursor.valid_for_read then
    U.fail("CURSOR_BUSY", "could not move item to cursor")
  end
  local params = {position = pos, direction = dir}
  -- Verified live 2026-12-06: can_build_from_cursor / build_from_cursor always refuse while
  -- game.tick_paused. Lift the pause for this call only (no tick passes inside it). Inside
  -- on_tick during clock.run steps tick_paused is true as well, so macros need this too.
  local was_paused = game.tick_paused
  local ttr = game.ticks_to_run
  local function repause()
    if not was_paused then return end
    game.tick_paused = true
    -- keep a running clock.run step intact (the daemon pumps macros this way)
    if ttr > 0 and game.ticks_to_run ~= ttr then game.ticks_to_run = ttr end
  end
  if was_paused then game.tick_paused = false end
  local okc, can = pcall(function() return p.can_build_from_cursor(params) end)
  if not okc then
    repause()
    p.clear_cursor()
    U.fail("CANNOT_BUILD", "can_build_from_cursor raised: " .. tostring(can))
  end
  if not can then
    repause()
    p.clear_cursor()
    local code, why = B.diagnosis(p, place, pos, dir)
    U.fail(code, string.format("can_build_from_cursor=false at (%g,%g) (requested (%g,%g), size %dx%d): %s",
      pos.x, pos.y, requested.x, requested.y, place.tile_width, place.tile_height, why))
  end
  local before = inv.get_item_count(item) + (cursor.valid_for_read and cursor.count or 0)
  local okb, berr = pcall(function() p.build_from_cursor(params) end)
  repause()
  if not okb then
    p.clear_cursor()
    U.fail("CANNOT_BUILD", "build_from_cursor raised: " .. tostring(berr))
  end
  local after = inv.get_item_count(item) + (cursor.valid_for_read and cursor.count or 0)
  p.clear_cursor()
  local built = p.surface.find_entity(place.name, pos)
  if not built then
    local list = p.surface.find_entities_filtered{position = pos, name = place.name, limit = 1}
    built = list[1]
  end
  if not built then U.fail("BUILD_NOT_FOUND", "build_from_cursor ran but no " .. place.name .. " at position") end
  st.push_event("act.built", {name = built.name, position = U.rpos(built.position)})
  return {name = built.name, position = U.rpos(built.position), requested = U.rpos(requested),
          snapped = pos.x ~= requested.x or pos.y ~= requested.y,
          direction = built.direction, unit_number = built.unit_number, items_used = before - after}, built
end

return B
