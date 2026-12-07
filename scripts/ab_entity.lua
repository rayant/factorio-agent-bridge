-- Shared entity helpers (0.4.0, moved out of ab_world so the macros can use them):
-- entity lookup by position/unit_number, inventories by role, status names, hand-craftability.
-- Read-only: nothing here changes the game.
local U = require("scripts.ab_util")

local E = {}

function E.surface_arg(args, default)
  if args.surface == nil then return default end
  local s = game.get_surface(args.surface)
  if not s then U.fail("BAD_ARGS", "unknown surface: " .. tostring(args.surface)) end
  return s
end

local SKIP_AT_POS = {character = true, resource = true, ["entity-ghost"] = true, ["item-entity"] = true}

-- Own-force entity with this unit_number near the player. Verified live 2026-12-06:
-- game.get_entity_by_unit_number returns nil for a freshly built burner-mining-drill /
-- stone-furnace, so a nearby scan is the fallback.
function E.by_unit_number(n, p)
  local e = n and game.get_entity_by_unit_number(n)
  if n and not (e and e.valid) and p and p.valid then
    local near = p.surface.find_entities_filtered{force = p.force, position = p.position, radius = 160}
    for _, cand in pairs(near) do
      if cand.valid and cand.unit_number == n then e = cand; break end
    end
  end
  if e and e.valid then return e end
  return nil
end

-- Target entity by unit_number or position. At a position prefer a real building (not a
-- resource/character/ghost); fall back to the nearest within 0.7 tiles, then to a resource.
function E.target(args, p)
  if args.unit_number ~= nil then
    local n = tonumber(args.unit_number)
    local e = E.by_unit_number(n, p)
    if not e then U.fail("NO_ENTITY", "no entity with unit_number " .. tostring(args.unit_number)) end
    return e
  end
  if args.position == nil then U.fail("BAD_ARGS", "position or unit_number required") end
  local pos = U.pos(args.position)
  local surf = p and p.surface or game.get_surface("nauvis")
  surf = E.surface_arg(args, surf)
  local list = surf.find_entities_filtered{position = pos, name = args.name}
  local fallback
  for _, e in ipairs(list) do
    if not SKIP_AT_POS[e.type] then return e end
    if e.type ~= "character" then fallback = fallback or e end
  end
  local near = surf.find_entities_filtered{position = pos, radius = 0.7, name = args.name}
  local best, bd
  for _, e in ipairs(near) do
    if not SKIP_AT_POS[e.type] then
      local d = U.dist(e.position, pos)
      if not bd or d < bd then best, bd = e, d end
    end
  end
  if best then return best end
  if fallback then return fallback end
  U.fail("NO_ENTITY", string.format("no entity at (%g,%g)", pos.x, pos.y))
end

function E.enum_name(enum, v)
  if v == nil then return nil end
  for name, val in pairs(enum) do
    if val == v then return name end
  end
  return tostring(v)
end

function E.status_name(e)
  local ok, s = pcall(function() return e.status end)
  if ok then return E.enum_name(defines.entity_status, s) end
  return nil
end

function E.role_of(name)
  if not name then return nil end
  if name == "fuel" then return "fuel" end
  if name == "burnt_result" then return "burnt" end
  if name == "chest" or name:match("_main$") or name:match("_trunk$") or name == "cargo_wagon" then return "chest" end
  if name:match("_input$") then return "input" end
  if name:match("_output$") then return "output" end
  if name:match("_ammo$") then return "ammo" end
  if name:match("_modules$") then return "modules" end
  return nil
end

-- Inventories of an entity by role: fuel, input, output, chest, burnt, ammo, modules.
function E.inventories(e)
  local roles = {}
  local taken = {}
  local okmax, max = pcall(function() return e.get_max_inventory_index() end)
  if okmax and type(max) == "number" then
    for i = 1, max do
      local okn, name = pcall(function() return e.get_inventory_name(i) end)
      local oki, inv = pcall(function() return e.get_inventory(i) end)
      local role = okn and oki and E.role_of(name) or nil
      if inv and role and not roles[role] then
        roles[role] = inv
        taken[i] = true
      end
    end
  end
  local okf, fuel = pcall(function() return e.get_fuel_inventory() end)
  if okf and fuel and not roles.fuel and not taken[fuel.index] then roles.fuel = fuel end
  local oko, outp = pcall(function() return e.get_output_inventory() end)
  if oko and outp and not taken[outp.index] and not roles.output and not roles.chest then roles.output = outp end
  return roles
end

function E.contents(inv)
  local out = {}
  for _, it in ipairs(inv.get_contents()) do
    out[#out + 1] = {name = it.name, n = it.count, q = it.quality ~= "normal" and it.quality or nil}
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- true / false / nil (unknown: no character to ask)
function E.hand_craftable(p, recipe)
  if not recipe.enabled then return false end
  for _, ing in ipairs(recipe.ingredients) do
    if ing.type == "fluid" then return false end
  end
  if not (p and p.character) then return nil end
  local cats = p.character.prototype.crafting_categories or {}
  local ok, rc = pcall(function() return recipe.categories end)
  if ok and type(rc) == "table" then
    for _, c in ipairs(rc) do if cats[c] then return true end end
    return false
  end
  return nil
end

return E
