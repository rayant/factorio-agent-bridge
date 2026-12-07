-- AUDITED item mover (0.3.0). This is the ONLY file of the mod allowed to call
-- LuaInventory.insert/remove (tests/live/test_mod_lua.py greps for it).
-- Every insert here puts back exactly what was just removed from another real inventory,
-- so items are conserved: nothing is created, nothing is destroyed.
local st = require("scripts.ab_state")

local M = {}

-- Move up to `count` items named `item` from inventory `src` to inventory `dst`.
-- Returns (moved, reason). `reason` explains a short move; `lost` is reported if the
-- engine refused to take back a remainder (must never happen; surfaced loudly if it does).
function M.move(src, dst, item, count, audit)
  local have = src.get_item_count(item)
  local n = math.min(count, have)
  if n <= 0 then return 0, "source has no " .. item end
  local room = dst.get_insertable_count(item)
  n = math.min(n, room)
  if n <= 0 then return 0, "target is full or does not accept " .. item end
  local removed = src.remove({name = item, count = n})
  if removed <= 0 then return 0, "remove returned 0" end
  local inserted = dst.insert({name = item, count = removed})
  local lost = 0
  if inserted < removed then
    local back = src.insert({name = item, count = removed - inserted})
    lost = removed - inserted - back
  end
  local rec = {item = item, requested = count, removed = removed, moved = inserted, returned = removed - inserted - lost,
               lost = lost}
  if audit then for k, v in pairs(audit) do rec[k] = v end end
  st.push_event("transfer", rec)
  if lost > 0 then st.push_event("error", {where = "transfer", msg = "items lost: " .. lost .. " " .. item}) end
  -- 0.6.0: remember what the CHARACTER carried into a chest / machine input by hand
  -- (base.summary flags such a block as "ручная подача" when no belt or inserter feeds it)
  if audit and audit.direction == "put" and audit.unit_number and inserted > 0
      and (audit.inventory == nil or audit.inventory == "chest" or audit.inventory == "input") then
    local s = st.get()
    s.hand_fed = s.hand_fed or {}
    local rec = s.hand_fed[audit.unit_number]
    if not rec then
      rec = {n = 0}
      s.hand_fed[audit.unit_number] = rec
    end
    rec.n = rec.n + inserted
    rec.tick = game.tick
    rec.item = item
  end
  local reason
  if inserted < count then reason = inserted < n and "target accepted less" or "limited by source/target" end
  return inserted, reason
end

-- Put items the ENGINE removed from an entity (e.g. LuaEntity.set_recipe's return value)
-- into the player's inventory. Conserved: these items left the entity in the same call.
-- Returns the list of {name, count, kept, lost}.
function M.restore(dst, items)
  local out = {}
  for _, it in ipairs(items or {}) do
    local name, count = it.name, it.count or 0
    if count > 0 then
      local kept = dst.insert({name = name, count = count, quality = it.quality})
      out[#out + 1] = {name = name, count = count, kept = kept, lost = count - kept}
      st.push_event("transfer", {item = name, restored = kept, lost = count - kept, why = "set_recipe"})
    end
  end
  return out
end

return M
