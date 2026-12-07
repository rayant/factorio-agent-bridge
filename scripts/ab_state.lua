-- Persistent mod state (lives in `storage.ab`) and the event ring buffer.
local M = {}

M.VERSION = "0.8.4"
M.RING_CAP = 512        -- events kept in the ring buffer
M.FINISHED_JOBS_KEEP = 64

function M.init()
  storage.ab = storage.ab or {}
  local s = storage.ab
  s.events = s.events or {}       -- seq -> {seq, tick, type, data}
  s.ev_seq = s.ev_seq or 0
  s.jobs = s.jobs or {}           -- job id -> job
  s.job_seq = s.job_seq or 0
  s.on_tick_count = s.on_tick_count or 0
  s.last_on_tick = s.last_on_tick or -1
  s.cmd_count = s.cmd_count or 0
  s.last_cmd_tick = s.last_cmd_tick or -1
  s.bp_slots = s.bp_slots or {}   -- blueprint key -> slot index in s.bp_inv
  s.path_req = s.path_req or {}   -- request_path id -> walk job id (0.3.0)
  s.hand_fed = s.hand_fed or {}   -- unit_number -> {n, tick, item}: items the character put in by hand (0.6.0)
  -- s.bp_inv is created lazily (LuaInventory from game.create_inventory)
end

function M.get()
  return storage.ab
end

-- Append an event to the ring buffer. `data` must be JSON-serialisable.
function M.push_event(ev_type, data)
  local s = storage.ab
  if not s then return end
  s.ev_seq = s.ev_seq + 1
  s.events[s.ev_seq] = {seq = s.ev_seq, tick = game.tick, type = ev_type, data = data}
  s.events[s.ev_seq - M.RING_CAP] = nil
end

-- Return events with seq > since (oldest first), at most `limit`.
function M.poll_events(since, limit)
  local s = storage.ab
  local first = math.max(since + 1, s.ev_seq - M.RING_CAP + 1, 1)
  local out = {}
  local n = 0
  for seq = first, s.ev_seq do
    local ev = s.events[seq]
    if ev then
      n = n + 1
      out[n] = ev
      if n >= limit then break end
    end
  end
  local oldest = math.max(s.ev_seq - M.RING_CAP + 1, 1)
  return out, s.ev_seq, (since + 1 < oldest and s.ev_seq >= oldest)
end

return M
