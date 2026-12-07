# agent-bridge ops (mod 0.8.1) and RCON gateway

## Transport

- Game side: mod `mods/agent-bridge`, custom command `/ab <json>` (registered with
  `commands.add_command`). Request `{"id","op","args"}`. Response, one line, via
  `rcon.print(helpers.table_to_json(..))` (or `player.print` if typed in chat):
  `{"id","ok":true,"tick","result"}` or `{"id","ok":false,"tick","err":{"code","msg"}}`.
  Every handler runs inside `pcall`; Lua errors come back as `LUA_ERROR`.
- Daemon side: `factoriod.gateway` (stdlib only). `RconClient` = Source RCON (auth, length-
  prefixed packets, optional sentinel for multi-packet replies, lock-serialised calls,
  lazy reconnect, never re-sends a command that may have reached the game).
  `Gateway.call(op, args)` validates required args, returns `result` or raises
  `GatewayError(code, msg)`; `acall` is the asyncio wrapper. `connect(host, port, password)`.
  `fake_server.FakeRconServer` for tests (`python -m unittest discover tests`).
- Mod hard rules: no `create_entity`, no item spawning, no teleport. Items only move
  inventory -> cursor -> world (`transfer_stack`, `build_from_cursor`, `clear_cursor`) and, since 0.3.0,
  character <-> entity inventories through ONE audited helper `scripts/ab_transfer.lua` (`move`: remove from
  the source, insert exactly that into the target, put any remainder back; `restore`: items the engine itself
  removed in `set_recipe`). `tests/live/test_mod_lua.py` fails if `insert`/`remove` item calls, `create_entity`,
  `teleport`, `set_item`, `spill_item_stack`, `insert_fluid`/`add_fluid` or `clone` appear anywhere else.

## Ops

| op | args | result |
|----|------|--------|
| `ping` | – | `{pong, version, cmd_tick, clock}` |
| `clock.status` | – | `{tick, tick_paused, ticks_to_run, speed, on_tick_count, last_on_tick, cmd_count}` |
| `clock.hold` | – | pauses (`tick_paused=true`, `ticks_to_run=0`), returns status |
| `clock.run` | `ticks` 1..216000 | paused + `ticks_to_run=N` |
| `clock.free` | `speed?` clamped 0.25..8 | unpaused |
| `state.summary` | `top?` (10) | `{tick, clock, players[{index,name,controller,surface,position,health,inventory_top[{name,q,n}],crafting_queue}], surfaces{name:{characters[]}}, research{name,progress}, evolution{surface:f}, running_jobs}` |
| `region.query` | `area` `[[x1,y1],[x2,y2]]` max 64x64, `surface?` (nauvis) | `{surface, area, count, truncated, entities[{n,t,p,d?,a?,g?}]}` (n=name, t=type, p=pos, d=direction, a=resource amount, g=ghost name; cap 2000) |
| `act.walk` | `to`, `pathfind?` (true), `tolerance?` (0.5, min 0.3), `timeout_ticks?` (7200; 3600 without pathfind), `player?` | job view; states `queued` (waiting for the path) `running done stuck no_path timeout cancelled`; progress `{pos, dist, waypoints_left, path, path_len, path_requests, repaths?}` |
| `act.mine` | `position`, `count?` (items, 1), `name?`, `timeout_ticks?` | job view + `target{name,type,position}`; resources (ore/stone/coal) need `resource_reach_distance` (2.7) +0.3, others `can_reach_entity`; nothing's box at the point -> nearest minable within 1.5 tiles; progress `{mined, items{name:n}, mining_progress, amount?}`; fails `NO_ENTITY` / `NOT_IN_REACH` (msg: distance and reach) |
| `act.craft` | `recipe`, `count?` | job view + `requested`, `started` |
| `act.build` | `name` (item), `position`, `direction?` (name or number) | sync: `{name, position, requested, snapped, direction, unit_number, items_used}`. The position is snapped to the entity grid first (odd tile size -> `n+0.5`, even -> integer; east/west swaps w/h). On refusal: `NO_RESOURCES` (mining drill, no minable ore in its area, otherwise placeable), `BLOCKED` (`can_place_entity` manual check false), else `CANNOT_BUILD`; msg carries the snapped/requested position and the diagnosis |
| `bp.import` | `key`, `string` | `{key, slot, import_code, setup, entities}` |
| `act.ghost` | `key`, `position`, `direction?`, `build_mode?` normal/forced/superforced | `{key, ghosts, by_name}` |
| `save.checkpoint` | `name` `[A-Za-z0-9_-]{1,64}` | `{name, method: server_save|auto_save, requested_tick}` |
| `integrity.get` (0.8.0) | none (read, all roles) | `{tainted, first_taint_tick, count, mode ("block"/"record"), incidents[{tick, player, player_index, kind, command?, parameters? (<=200 chars), neutralised?, reason?, note?}] (last 200), active[], console_command_used, incident_cap}`; runs a scan first |
| `view.screenshot` (0.8.1) | `position` {x,y}, `zoom?` (0.3, 0.05..2), `resolution?` {x,y} (1920x1080, max 3840x2160, min 16), `surface?` (nauvis), `show_entity_info?` (true), `daytime?` (0, 0..1), `name?` | `{path, tick, position, zoom, resolution, surface}`; `path` = `agent-bridge/shots/<tick>-<name>.png` relative to script-output; `name` is lowercased, anything outside `[a-z0-9_-]` becomes `_`, max 40 (empty -> `shot`); read, all roles; only calls `game.take_screenshot` (no state change); `BAD_ARGS` on any out-of-range value |
| `view.coords` (0.8.1) | `area` `[[x1,y1],[x2,y2]]` (max 512x512) or `position`+`radius?` (32, max 256), `surface?`, `filter?{force: player(default)/enemy/all, types?[], names?[]}` | `{surface, force, area?, position?, radius?, count, truncated, max:500, entities[{n,t,p,f}]}` (n=name, t=type, p=pos, f=owner force; first 500 found); read, all roles |
| `events.poll` | `since?` (0), `limit?` (200, max 500) | `{events[{seq,tick,type,data}], last_seq, dropped}` (ring of 512) |
| `job.status` | `job?` | one job view or `{jobs[]}` |
| `job.cancel` | `job` | job view |
| `debug.echo` | `bytes?`, `data?` | `{received, data}` (payload spike only) |
| `research.get` | – | `{current{name,level,progress,units}?, queue[names, max 10], researched, total}` |
| `flows.get` | `items?` [names], `window?` 5s/1m/10m(default)/1h/10h, `surface?`, `all_surfaces?` | `{window, unit:"per_minute", surfaces{name:{produced{item:n}, consumed{item:n}}}}`; without `items` only non-zero items, max 60 |
| `power.get` | `position?` (else the acting character), `radius?` (32, max 64), `surface?` | nearest own pole's network: `{network, pole, produced_mw, consumed_mw, satisfaction?, sampled, starved, producers{}, consumers{}}` or `{reason}` when no pole. satisfaction = share of sampled consumers (48 tiles around the pole) not in `low_power`/`no_power` |
| `alerts.get` | `limit?` (50) | `{count, alerts[{type, surface, tick, entity?, position?, prototype?}]}` newest first |
| `enemies.scan` | `radius?` (160, max 512), `position?`, `surface?` | `{center, radius, evolution, pollution (at center), clusters[{position, distance, spawners, worms, names{}}] (max 30, nearest first, 24-tile greedy clustering), total, units_near (64 tiles)}` |
| `resources.scan` | `radius?` (64, max 160), `position?`, `surface?` | `{patches[{name, tiles, amount, center, bbox[[x1,y1],[x2,y2]], distance}] (max 40, nearest first), resource_tiles}`; tiles of one resource within 2 tiles of each other form one patch |
| `inventory.get` | `player?` | `{player, items[{name,q,n}], slots, free_slots, cursor?, crafting_queue[{recipe,n}]}` |
| `tiles.scan` (0.3.0) | `radius?` (64, max 256), `kinds?` (["water"]), `position?`, `surface?` | `{center, radius, water:[{nearest{x,y}, distance, tiles, bbox[[x1,y1],[x2,y2]]}] (max 20, nearest first), water_total{tiles, clusters, truncated}}`; water = tile prototypes whose collision mask has `water_tile` (else name contains "water"); clustering on a 4-tile grid, touching cells = one cluster; at most 60000 tiles read |
| `entity.get` (0.3.0) | `position` or `unit_number`, `name?` | `{name, type, unit_number, position, direction?, force, health, status (defines.entity_status name), recipe?, crafting_progress?, amount? (resource), inventories{fuel,input,output,chest,burnt,ammo,modules: [{name,n,q?}], <role>_free_slots}, fluids?{name:amount}, mining_target?{name,position,amount}, burning?, remaining_fuel_mj?, reach{distance, can_reach}}`. At a position a building wins over resource/character/ghost; else nearest within 0.7 tiles; roles come from `get_inventory_name` (`fuel`, `*_input`, `*_output`, `chest`/`*_main`/`*_trunk`, `burnt_result`, `*_ammo`, `*_modules`), then `get_fuel_inventory`/`get_output_inventory` |
| `recipes.get` (0.3.0) | `name` | `{name, ingredients[{type,name,amount}], products[{type,name,amount|amount_min/max,probability}], energy, category (first of categories), categories, enabled, hand_craftable, craftable_now?}`; hand_craftable = enabled, no fluid ingredient, a category in the character's `crafting_categories` |
| `research.set` (0.3.0) | `queue` [tech names] | writes `force.research_queue`; `{queue (as the game accepted it), rejected[{name, reason: unknown|already researched|refused by the game}], current}` |
| `act.transfer` (0.3.0) | `position` or `unit_number`, `item`, `count?` (all available), `inventory?` fuel/input/output/chest/burnt/ammo/`auto` (default), `direction?` put/take (put) | `{moved, requested, item, direction, inventory, reason?, entity{name,unit_number,position}, player_has, entity_has}`; `auto` put tries fuel, input, ammo, chest (first that accepts), take tries output, chest, burnt, fuel, input, ammo. Reach = `can_reach_entity`. `moved` may be 0 (with `reason`) when the target refuses; ring event `transfer` per move. Errors `NOT_IN_REACH NO_INVENTORY BAD_ARGS NO_ENTITY` |
| `act.set_recipe` (0.3.0) | `position` or `unit_number`, `recipe` (""/missing = clear) | assembling machines only; `{entity, recipe, previous, changed, returned[]}`; refuses `NOT_EMPTY` while any non-module inventory holds items (nothing may be dropped), `RECIPE_LOCKED`, `BAD_RECIPE` (category not in the machine's crafting_categories), `NOT_IN_REACH` |

| `macro.gather` (0.4.0) | `item`, `count` (1..5000), `near?` {x,y}, `timeout_ticks?` (36000) | job view; `result{gained, position}` |
| `macro.craft` (0.4.0) | `recipe`, `count` (1..1000), `timeout_ticks?` | job view; `result{crafted, missing{item:n}}` |
| `macro.place` (0.4.0) | `name` (item), `position`, `direction?`, `fuel?{item,count}`, `input?{item,count}`, `timeout_ticks?` | job view; `result{unit_number, position, status, fuel_added, input_added}` |
| `macro.drill_line` (0.4.0) | `resource` (entity name, e.g. iron-ore), `count` (1..20), `output` furnace/chest/none, `fuel{item, per_entity}`, `near?`, `timeout_ticks?` | job view; `result{placed[{drill, position, output?, output_position?}], skipped_reason?, missing?}` |
| `macro.service` (0.4.0) | `area` [[x1,y1],[x2,y2]] (max 128x128) or `positions` [{x,y}..]; at least one of `fuel?{item, per_entity}`, `collect?[items]`, `refill_input?{item, per_entity}`; `timeout_ticks?` | job view; `result{visited, fuel_added, collected{item:n}, input_added}` |
| `macro.place_blueprint` (0.5.0) | `string` (blueprint string, plain blueprint, <= 300 entities), `position` {x,y} (rounded to integers = the ANCHOR, see below), `direction?` 0\|4\|8\|12 or north/east/south/west (turns the whole blueprint clockwise, default 0), `fuel?{item, per_entity}` (burner entities: boiler, burner inserter/drill, stone furnace...), `set_recipes?` (default true), `timeout_ticks?` (default max(36000, 600 per entity), cap 216000) | job view; `result{placed, total, failed[{name, position, reason}] (max 40), unit_numbers[], fuel_added, recipes_set, recipes_failed[], anchor, direction, missing?{item:n}, rotated_fix?, underground_mismatch?}` |
| `macro.belt` (0.6.0) | `from` {x,y}, `to` {x,y} (tiles: floor of the coordinates), `item?` (what the belt will carry: only a warning when it joins a belt holding something else), `avoid_radius?` (default 1, 0..6: soft cost near own buildings), `max_len?` (200, 1..200), `belt?` (item, default transport-belt; its underground item is derived by name), `direction?` (only for a one-tile path), `timeout_ticks?` (default max(36000, 300 per max_len tile), cap 216000) | job view; `result{placed, path_len, start{x,y}, end{x,y}, undergrounds (pairs), belts, replans, need{item:n}, missing?{item:n}, joined?{x,y,dir}, warnings?[], rotated_fix?, underground_mismatch?, skipped_reason?}` |
| `macro.inserter_link` (0.6.0) | `from_entity` {x,y} (a machine or chest), `to` {x,y} (the belt tile), `mode?` output (machine -> belt, default) / input (belt -> machine), `inserter?` (item, default inserter), `pole?` (item, default small-electric-pole, false = none), `timeout_ticks?` | job view; `result{mode, inserter{unit_number, position}, pickup, drop, rotated_fix?, pole?{position}, powered, warnings?[], missing?{item:n}}` |
| `site.find` (0.5.0, read) | `string` OR `size{w,h}` (1..64), `near?` {x,y} (default the character), `radius?` (48, max 96), `needs?` `water_edge` \| `ore:<name>` \| `clear` (default), `direction?` (default: all four rotations are tried), `surface?` | `{candidates[{position{x,y}, direction, distance}] (<= 5, nearest first), checked, truncated, needs, near, radius, entities, bbox{w,h}, anchor, note?}` — builds nothing |
| `base.summary` (0.4.0, read) | `radius?` (32, max 128), `position?` (else the character), `fuel_low?` (5), `surface?` | `{center, radius, total, truncated, ghosts, entities[{name, n, status{status:n}}] (max 40), not_working[{name,status,position}] (max 15, nearest first), not_working_total, fuel_low[{name,position,fuel,status}] (max 15), fuel_low_total, fuel_low_threshold, stored{chests{item:n}, outputs{item:n}}, player{position, inventory{item:n} (top 20), free_slots, crafting_queue}}` — own force, characters excluded; "not working" = a status other than working/normal/fully_charged/charging/discharging/waiting_for_source_items |

Job view: `{job, kind, state: queued|running|done|stuck|no_path|timeout|failed|cancelled, reason, started_tick, ended_tick, progress}`
(+ `parent` on a macro's child job; + `summary_ru`, `steps`, `result`, `child` on a macro job).
`queued` and `running` are the active states (the daemon keeps pumping the clock for both).

Walk with the pathfinder (0.3.0): `LuaSurface.request_path{bounding_box = character collision box + 0.1,
collision_mask = character prototype's, start, goal, force, radius = max(0.5, tolerance), entity_to_ignore =
character, can_open_gates, pathfind_flags{cache=false, prefer_straight_paths, no_break}}`; the job stays `queued`
until `on_script_path_request_finished{id, path?, try_again_later}` (any number of ticks later; it only arrives while
the game ticks, so step with `clock.run`). `try_again_later` -> request again 10 ticks later; no path -> `no_path`.
Waypoints (plus the exact goal) are followed with an 8-way `walking_state` set every tick (a waypoint counts as
reached within 0.35 tiles). Progress = the shortest remaining route length seen; < 0.1 tile of progress in two
60-tick windows -> one new path request from the current position, a second stall -> `stuck`.
`pathfind:false` keeps the old straight line.
Jobs advance only in `on_tick` (so they freeze with `tick_paused`). A new walk/mine cancels
the player's running walk/mine. STUCK = 2 consecutive 60-tick windows without progress
(walk: distance travelled; mine: items + mining progress). Ring events: `job.started|done|stuck|no_path|timeout|failed|cancelled`, `transfer{item,moved,...}`, `act.set_recipe`, `research.set`,
`clock.hold|run|free`, `act.built`, `bp.ghosts`, `save.requested`, `research.finished`,
`player.died{player,cause?}`, `entity.died{name,type,position,surface,killer_force?,cause?,by_enemy}` (own force `player`),
`player.damaged{player,health,damage,cause?,position}` (characters only, at most one per player per 600 ticks), `error`.

Watchdog (0.2.0): evaluated inside every `events.poll` (works while paused), edge-triggered. When a
condition turns on the ring gets `watchdog.research_idle`, `watchdog.low_health{player,health,max}` (< 50%),
`watchdog.enemies_near{player,units,radius}` (enemy units within 48 tiles of a character),
`watchdog.no_character{player}` (ghost controller = dead, waiting to respawn); when it turns off,
`watchdog.cleared{key}`. `events.poll` also returns `watchdog` = the active keys (e.g. `"low_health:1"`).
Error codes: `BAD_REQUEST BAD_JSON UNKNOWN_OP BAD_ARGS NO_PLAYER NO_CHARACTER NO_ENTITY NOT_IN_REACH
RECIPE_LOCKED MISSING_INGREDIENTS CANNOT_CRAFT NOT_PLACEABLE MISSING_ITEM NO_CURSOR CURSOR_BUSY CANNOT_BUILD
NO_RESOURCES BLOCKED BUILD_NOT_FOUND BP_FULL BP_IMPORT_FAILED NOT_BLUEPRINT NO_BLUEPRINT NO_JOB AREA_TOO_LARGE LUA_ERROR ENCODE_ERROR
NO_INVENTORY NOT_EMPTY BAD_RECIPE RESEARCH_FAILED`; 0.6.0 (macro results): `START_BLOCKED TO_BLOCKED NO_PATH TOO_LONG
MISSING_ITEMS UG_PAIRING UNREACHABLE ROTATE_FAILED NO_SPOT WRONG_DIRECTION`;
gateway adds `TRANSPORT NO_RESPONSE`.
The acting player defaults to the first connected player with a character (`args.player` overrides).

## Macro ops (mod 0.4.0)

All `macro.*` ops (five in 0.4.0, `place_blueprint` 0.5.0, `belt`/`inserter_link` 0.6.0) are builder + write-lease ops (daemon ACL: prefix `macro.` = write, all of them in `acl.JOB_OPS`,
so the clock policy pumps them like `act.walk`; the daemon also re-adopts jobs still active in the mod after a reconnect).
Each returns the job view at once (`state: running`, or already `failed` for a fail-fast check) and runs to completion in
`on_tick`. Final view: `{state: done|failed|stuck|cancelled, reason, summary_ru, steps:[short Russian lines, last 40],
result:{...}}`; `job.done|failed|stuck|cancelled` ring events carry `summary_ru` (and `parent` for child jobs).

Mechanics: a macro is a job of kind `macro.<name>` (`scripts/ab_macro.lua`) that owns at most one CHILD job at a time — the
existing `walk` (pathfinder), `mine` and `craft` jobs (`parent` = macro id). `on_tick` walks a sorted snapshot of the active
job ids (handlers create jobs); the macro's handler runs only when its child is not active and gets the finished child as
input. Building goes through `scripts/ab_build.lua` (the old act.build core: inventory -> cursor -> world, pause lifted for the
call only, `ticks_to_run` of a running clock.run step restored); item moves through `ab_transfer.move` only.
- One macro per player: a new macro cancels the running one (`superseded`). An agent `act.walk`/`act.mine` supersedes the
  macro's walk/mine child -> macro `cancelled`/`SUPERSEDED`; `job.cancel` on the macro cancels its child (`parent`);
  `job.cancel` on the child -> macro `cancelled`/`CANCELLED`.
- Timeout: `timeout_ticks` (default 36000, capped at 216000) -> `stuck`/`TIMEOUT`. Children: walk 3600, mine 3600, craft
  36000 ticks.
- A Lua error inside any job's handler ends THAT job `failed`/`LUA_ERROR` (one `error` ring event, `where = job.<kind>`);
  other jobs keep running (each handler runs under its own pcall in `on_tick`).
- Failure cap: 5 unreachable/stalled targets (gather) or failed spots (drill_line) or unreachable entities (service).
- `macro.gather`: wood -> entities of type `tree`; anything else -> `resource`, then `simple-entity` (rocks), matched by
  `prototype.mineable_properties.products` (or name == item; resources needing a fluid are skipped). Search radius
  12/32/64/100 around `near` (else the character), nearest to `near` (else the character) first; ore tiles under an own building are
  skipped. Walk within 1.5 (ore) / 2.5 (tree) tiles, mine child with count = what is still missing; gained = inventory delta.
  Depleted target -> next; walk not done / mine stuck -> target blacklisted. Stops `failed`: `INVENTORY_FULL`
  (main inventory cannot take the item), `NO_TARGET`, `UNREACHABLE` (or `stuck` when the last failure was a stall).
- `macro.craft`: plan = post-order over same-name hand-craftable recipes using the inventory as is (intermediates first,
  target last); anything without such a recipe (plates, fluids) -> `result.missing`, `failed`/`MISSING_ITEMS` right in the
  command (nothing consumed). Each plan step: `begin_crafting{count = min(left, get_craftable_count), silent}` + craft child;
  `crafted` counts runs of the target recipe (on_player_crafted_item).
- `macro.place`: fail fast `MISSING_ITEMS` (item, fuel, input); walk within 3 tiles of the spot when farther than
  build_distance-1; build; when refused (BLOCKED/CANNOT_BUILD) with the character within 2.6 tiles it steps 3.5 tiles away
  once and retries; then puts fuel/input (`act.transfer` rules: reach checked).
- `macro.drill_line`: always burner-mining-drill facing NORTH. Candidate spots: 2x2 blocks whose four tiles all hold
  `resource` (from find_entities_filtered over radius 16/32/64/128, nearest to `near`/character first, max 300), checked at pick
  time with `surface.can_place_entity{manual}` for the drill AND its output: stone-furnace centred (x, y-2) (covers the
  drop point), wooden-chest at the drop tile (vector_to_place_result, measured live {-0.35,-1.3} -> (x-0.5, y-1.5)).
  Per drill: walk, build drill, build output (failure is logged, drill kept), top fuel up to `per_entity` in the drill and
  the furnace. Fail fast `MISSING_ITEMS` (drills, outputs, fuel = per_entity x (count + furnaces)). `done` with all placed;
  `done`/`PARTIAL` + `skipped_reason` when spots ran out or 5 spots failed; `failed`/`NO_SPOT` with none placed.
- `macro.service`: own entities in `area` (or at `positions`) with an inventory the call touches; greedy nearest-neighbour
  route from the character, max 40; walks within 4 tiles only when out of reach. Per entity: fuel topped up to
  `per_entity`, `collect` items taken from output/chest inventories, input topped up to `per_entity`. `failed`/
  `INVENTORY_FULL` when the character cannot take more; running out of fuel is logged and the round continues.

## Belts and the "unconnected" read (mod 0.6.0)

Why: the owner's rule is that production blocks are fed by belts/inserters, not by the character's hands. Code:
`scripts/ab_belt.lua` (planner, pure geometry), `scripts/ab_connect.lua` (topology read), the two macros in
`scripts/ab_macro.lua`, `hand_fed` bookkeeping in `scripts/ab_transfer.lua`. Same hard rules as before: every entity is
built by `ab_build.build` (inventory -> cursor -> world); nothing is created, no ghosts, no create_entity.

**macro.belt.** Planning happens inside the command (synchronous, like `site.find`): one `find_entities_filtered{area}` over
the window around the endpoints (+25 tiles), occupied tiles from the entities' boxes, and `surface.can_place_entity{belt,
build_check_type=manual, force}` per visited tile (cached, cap 30000 calls). A* over 4-neighbour tiles, state = (tile,
arrival direction, "came out of an underground"). Cost: step 1, turn +0.15, a tile within `avoid_radius` of an own building
+1.5 (not within 2 tiles of an endpoint), the tile an existing belt flows into +25 (we would be fed by it), underground
pair = its length + 8. Undergrounds only when the character holds >= 1 pair; the entrance sits on a tile entered straight (or the
start), the exit 2..`max_underground_distance` (5) tiles ahead on a free tile, the exit continues straight, never under another
underground of the same axis. If the plan needs more pairs than held it is re-planned without undergrounds; if that has no path
but undergrounds would, the job fails `MISSING_ITEMS` with the underground count. Endpoints: `from` must be free (`START_BLOCKED`),
`to` free (`TO_BLOCKED`) OR an existing `transport-belt`: then the path ends on a free tile next to it and the last belt faces it
(side-load, or from behind with +2 cost; never head-on); the target belt is not rebuilt (`result.joined`). `NO_PATH`,
`TOO_LONG` (> max_len tiles, undergrounds count their span). Fail fast `MISSING_ITEMS`: `result.need` / `result.missing`
(belts = nodes of kind belt, undergrounds = 2 per pair); nothing built.
Execution = `place_blueprint` pattern: queue in flow order, up to 8 builds per tick in reach (`build_distance - 1.5`), otherwise
a pathfinder walk to the tile 7 ahead (so the next ~15 tiles are in reach). Each belt: `ab_build.build{exact}` with the
planned direction, `entity.direction` fixed afterwards (`rotated_fix`); undergrounds: entrance placed first, then the exit in
line with the SAME direction, `belt_to_ground_type` must read input/output (else `failed`/`UG_PAIRING`, `underground_mismatch`).
A tile that turns out unbuildable (`BLOCKED`/`CANNOT_BUILD`) is added to a blocked set and the rest is re-planned from the last
built belt (rotated to the new first step), up to 3 times (`result.replans`); not possible when the last piece is an underground.
`result.path_len` = tiles spanned. `item` + a join: the target belt's two lines are read, other items -> `warnings`.

**macro.inserter_link.** Finds the machine/chest entity at `from_entity`; for each of the four sides of the belt tile `to`
it takes the neighbour tile as the inserter spot when the tile behind it lies inside the machine's box and the spot passes
`can_place_entity` + no entity on it (first match). Builds the inserter with the drop direction as the cursor direction,
then compares the engine's `drop_position` tile with the wanted one and flips `entity.direction` by 180 degrees if they differ
(`rotated_fix`; `WRONG_DIRECTION` when that does not help). If `electric_network_id` is nil (and the inserter is not a burner
one) it places a pole (`pole` item) on a free tile within 2 tiles of the inserter, preferring a spot near an existing pole
(<= 7 tiles); no pole item -> `warnings`, `powered:false`. `NO_SPOT` when no side fits.

**base.summary `unconnected`.** For each assembling machine with a recipe, lab, furnace and chemical plant in the radius:
connected when a mining drill drops into it, or an inserter drops into it and the inserter's pickup source is supplied:
a belt (upstream BFS through `belt_neighbours.inputs` and the underground partner, max 800 belts per summary, finds an
inserter/drill whose `drop_target` is a belt of the chain), a chest that an inserter drops into, or another machine that is
itself connected (depth 6). Otherwise it is listed: `none` (nothing drops into it), `empty` (source belt/chest is not fed),
`manual` (the chest/machine was only ever filled by the character: `ab_transfer.move` with `direction=put` into a
`chest`/`input` inventory records `storage.ab.hand_fed[unit_number] = {n, tick, item}`; a chest that an inserter feeds is
never manual). Each row `{name, position, reason (Russian), manual?: true}`; at most 20, `unconnected_total` is the full count.
Heuristic only: no item/recipe/throughput check (a belt carrying the wrong plate counts as fed); a belt chain longer than the
visit cap counts as fed; belts have no `unit_number`, they are keyed by position.

## Mod 0.6.0 — UNVERIFIED in the game (`spikes/game/spike13_belt.py` settles it)

- Covered by `tests/live/test_mod_belt.py` (lupa + mock): straight path, turn, one-tile path, obstacle without and with
  undergrounds (entrance/exit types, items used), MISSING_ITEMS (belts, undergrounds), join from the side and never head-on,
  TO/START_BLOCKED, TOO_LONG, avoid_radius, mixed-item warning, cancellation, a tile blocked after planning (re-plan), UG_PAIRING
  failure, a 100-tile path with walking, inserter_link (direction fix, pole, input mode, NO_SPOT, no pole item), the
  `unconnected` topology cases and the hand_fed record.
- Not proven in the engine: that `build_from_cursor` of an underground belt in line behind an unpaired entrance (same direction)
  becomes the EXIT (the mod has no way to set `belt_to_ground_type`, it is read-only; a mismatch ends the job `UG_PAIRING`);
  `can_place_entity{manual}` over trees/rocks/cliffs/own belts (own belts are excluded by the occupancy scan, the engine check
  decides terrain; a wrong "free" shows up as a BLOCKED build and one re-plan); that belts may be built on the tile the
  character stands on; the inserter direction convention of `build_from_cursor` (handled by the drop_position check);
  `LuaEntity.bounding_box` of belts; planning time of a 200-tile path (expansions are capped at 40000, calls at 30000);
  `belt_neighbours.inputs` of a belt fed from the side/back; `drop_target` of mining drills onto belts/furnaces.

## Blueprint ops (mod 0.5.0): `macro.place_blueprint`, `site.find`

Code: `scripts/ab_blueprint.lua` (decode, geometry, site search) + the macro in `scripts/ab_macro.lua`. No new way to touch
items: every entity is built by `ab_build.build` (inventory -> cursor -> world; `exact=true` skips the grid snap because the
position comes from the blueprint), fuel goes through `ab_transfer.move`, `set_recipe` leftovers through `ab_transfer.restore`.
No ghosts, no `build_blueprint`, no `create_entity`.

**Decoding.** `import_stack` into a one-slot scratch inventory (`game.create_inventory(1)`, kept in `storage.ab.bpd_inv`),
`get_blueprint_entities()`, `clear()`. Only plain blueprints (`NOT_BLUEPRINT` for books/planners; `BP_IMPORT_FAILED`,
`BP_EMPTY`, `BP_TOO_BIG` > 300, `BP_UNKNOWN_ENTITY`, `BP_NOT_PLACEABLE` when `items_to_place_this` is empty). Per entity the
mod reads `name, position{x,y}, direction (absent = north = 0), recipe, type` (underground-belt input/output). Mirror, wires,
control behaviour, item requests, tiles and quality are IGNORED.

**Anchor and rotation (the contract of both ops).** Footprint = `tile_width x tile_height` of the entity prototype, swapped
for east/west. The blueprint's bounding box of footprints has a centre; `c` = that centre rounded half up to integer tile
coordinates. `position` is rounded to integers (`P`). World position of an entity at blueprint position `e` for rotation `d`:
`P + R_d(e - c)`, `R_4(x,y) = (-y, x)`, `R_8 = (-x,-y)`, `R_12 = (y, -x)` (clockwise on screen, y grows south), direction
`(dir + d) % 16` (2.x 16-way: north 0, east 4, south 8, west 12). An integer translation keeps every entity on the grid
of its own size, also after a quarter turn. `site.find` returns exactly these integer anchors, so
`macro.place_blueprint{position: candidate.position, direction: candidate.direction}` is the matching call.

**macro.place_blueprint.** Fail fast at the call (job `failed` at once, nothing built): `MISSING_ITEMS` with
`result.missing{item:n}` (one item per entity + `fuel.per_entity` for every burner entity, the character's main inventory is
the only source); `SITE_BLOCKED` when an `offshore-pump` / `mining-drill` / `pumpjack` fails `surface.can_place_entity`
(manual check, entity direction, player force) at its world position (`result.failed`). Otherwise the build order is: pump,
other machines (boilers, engines, assemblers, furnaces, chests...), pipes, inserters, belts/undergrounds/splitters (entrances
before exits), poles/lamps; inside a class greedy nearest-neighbour from the character. The character walks (pathfinder, as
`macro.place`) to within 3 tiles when an entity is farther than `build_distance - 1.5`, builds up to 6 entities per tick when
they are in reach, steps aside once when its own body blocks a spot. After each build: if `supports_direction` and the
entity's `direction` differs from the blueprint's, it is assigned (`result.rotated_fix` counts it — covers the cursor vs
entity direction convention of inserters); recipe of an assembling machine via `set_recipe` when enabled for the force
(`recipes_failed` lists the rest); fuel into the `fuel` inventory (not topped up, exactly `per_entity`); underground belts
whose `belt_to_ground_type` differs from the blueprint's type are counted in `underground_mismatch`. A single entity that
cannot stand (BLOCKED / NO_RESOURCES / UNREACHABLE / ...) goes to `failed[]` and the macro continues; 10 failures stop it
(`TOO_MANY_FAILURES`). End: all placed -> `done`; some -> `done` + `reason PARTIAL`; none -> `failed` with the first reason.
`job.cancel` works as for every macro (what already stands stays).

**site.find.** Candidates are anchors where EVERY entity passes `can_place_entity{manual}` (entity direction + rotation),
plus the `needs` condition: `water_edge` = the blueprint's offshore pump(s) pass the same check on a shore tile (anchors are
derived from land tiles next to water within the radius, widening 16/32/64/96); `ore:<name>` = every mining drill's footprint
lies fully on tiles that hold that resource (anchors derived from ore tiles; the drill's MINING AREA may be larger, only the
footprint is tested); `clear` = integer anchors nearest to `near` first. `size{w,h}` mode searches a tile-aligned rectangle
(anchor = left-top + floor(size/2)) free of entities (resources, characters, items, ghosts ignored) and water; with
water_edge it needs water within 1 tile outside, with ore the whole rectangle on that resource. Budget 12000
`can_place_entity` calls per search (`truncated: true` when hit; `checked` = calls made). Results are at least `max(3,
bbox/2)` tiles apart. Tile-dependent entities are checked first (a miss costs one call). Nothing is built; one search can
take a noticeable fraction of a second in a big lake area (single command, tick-synchronous).

## Mod 0.5.0 — UNVERIFIED in the game (`spikes/game/spike12_blueprint.py` settles it)

- Covered by `tests/live/test_mod_blueprint.py` (lupa + mock; real blueprint strings from `design.blueprint`): all 18
  entities of the compiled `steam_power_4` land where the convention says for rotations 0/4/8/12, build order, fuel
  conservation, MISSING_ITEMS list, one blocked entity (PARTIAL), blocked pump (nothing built), too many failures,
  cancellation (before and after the first builds), direction fix, recipes, bad args; site.find water_edge (incl. the
  rotated case), clear, ore, size, budget; a returned candidate is placed for real in the mock.
- Not proven in the engine: `import_stack` in a `create_inventory(1)` stack and the position/direction values
  `get_blueprint_entities` returns for our strings; that `can_place_entity{manual}` accepts an offshore pump at the tile
  centre of a shore tile with the direction of the blueprint (and that the pump direction in `design/layout.py` = side of the
  water matches the engine's); the inserter direction convention of `build_from_cursor` (fixed afterwards via
  `entity.direction`, counted in `rotated_fix`); underground belt pairs (entrance/exit type through `build_from_cursor`);
  `burner_prototype` presence for boilers/furnaces (decides which entities get fuel); the RCON request size of a 2-10 KB
  blueprint string inside `/ab` (spike 8 measured the limits; strings of this size passed in spike 4 as `bp.import`);
  site.find cost in a real coastline (budget 12000 calls, expected well under a second).

## API names verified in `doc-html/runtime-api.json` (2.1.25, api_version 6)

Checked by script (class + inherited parent members, event fields, defines):
`commands.add_command(name, help, function)`, `CustomCommandData{name,tick,player_index?,parameter?}`,
`rcon.print`, `helpers.table_to_json`, `helpers.json_to_table`, `script.on_init/on_configuration_changed/on_event`;
`LuaGameScript`: `tick, tick_paused (rw), ticks_to_run (rw), speed (rw, min 0.01), connected_players, get_player,
get_surface, surfaces, forces, create_inventory(size), is_multiplayer(), server_save(name?), auto_save(allow_in_replay?, name?)`;
`LuaControl` (LuaPlayer inherits): `walking_state{walking,direction} (rw), mining_state{mining,position?} (rw),
update_selected_entity(position), can_reach_entity, character_mining_progress, begin_crafting{count,recipe,silent?} -> uint,
crafting_queue_size, get_craftable_count, get_main_inventory, cursor_stack, build_distance, position, surface, force`;
`LuaPlayer`: `character, index, name, controller_type, connected, can_build_from_cursor{position,direction?,build_mode?,...},
build_from_cursor{...}, clear_cursor(), print`;
`LuaEntity`: `health, position, name, type, supports_direction, direction, amount, ghost_name, minable, unit_number, valid, force`;
`LuaForce`: `current_research, research_progress, get_evolution_factor(surface?), recipes`; `LuaRecipe.enabled/name/valid`;
`LuaSurface`: `name, find_entities_filtered{area|position,name?}, find_entity(name, position)`;
`LuaInventory`: `get_contents() -> [{name,quality,count}], find_item_stack, get_item_count, # and [i]`;
`LuaItemStack`/`LuaItemCommon`: `valid_for_read, transfer_stack(stack, amount?), count, clear, import_stack(data) -> 0|-1|1,
is_blueprint, is_blueprint_setup, get_blueprint_entity_count, build_blueprint{surface,force,position,direction?,build_mode?,by_player?,skip_fog_of_war?}`;
`prototypes.item[..].place_result`; events `on_tick, on_player_mined_item{player_index,item_stack}, on_player_crafted_item{player_index,recipe,item_stack},
on_research_finished{research}, on_player_died, on_entity_died{entity}`; `defines.direction.{north..northwest}` (16-way enum),
`defines.build_mode.{normal,forced,superforced}`, `defines.controllers`.
Note from the docs: `server_save` "only actually saves when in multiplayer" (a GUI-hosted game is multiplayer).

0.2.0 additions, checked the same way: `LuaForce.get_item_production_statistics(surface)`, `research_queue`,
`technologies`, `LuaTechnology.{researched,level,research_unit_count}`; `LuaFlowStatistics.{input_counts,output_counts,
get_flow_count{name,category,precision_index}}` (item stats per minute, electric per tick), `defines.flow_precision_index.*`;
`LuaEntity.{electric_network_statistics, electric_network_id, status, max_health, player, prototype}`, `defines.entity_status.{low_power,no_power}`;
`LuaPlayer.get_alerts(filter)` -> `{surface_index:{alert_type:[Alert{tick,target?,position?,prototype?}]}}`, `defines.alert_type`;
`LuaSurface.{find_enemy_units(center,radius,force?), get_pollution(position), can_place_entity{name,position,direction,force,build_check_type}}`,
`defines.build_check_type.manual`; `LuaEntityPrototype.{tile_width,tile_height,type,mining_drill_radius,resource_categories,resource_category}`;
`LuaInventory.count_empty_stacks()`, `LuaControl.crafting_queue`; events `on_entity_damaged{entity,final_health,final_damage_amount,cause?}`
with filter `{filter="type", type="character"}`, `on_entity_died{entity,cause?,force?}`, `on_player_died{player_index,cause?}`;
`defines.controllers.ghost`.

0.3.0 additions, checked the same way (runtime-api.json 2.1.25): `LuaSurface.request_path{bounding_box, collision_mask,
start, goal, force, radius?, entity_to_ignore?, can_open_gates?, pathfind_flags?{cache,prefer_straight_paths,no_break,...}}
-> uint32`, event `on_script_path_request_finished{id, path?: PathfinderWaypoint[{position, needs_destroy_to_reach}],
try_again_later}`; `LuaSurface.find_tiles_filtered{position, radius, name, limit}`, `LuaTile.{name,position}`,
`prototypes.tile`, `LuaTilePrototype.collision_mask`; `LuaControl.{get_inventory, get_inventory_name, get_max_inventory_index,
resource_reach_distance, reach_distance, selected (rw), can_reach_entity}`; `LuaEntity.{get_fuel_inventory,
get_output_inventory, get_recipe, set_recipe(recipe?, quality?) -> removed items, status, mining_target, burner,
crafting_progress, get_fluid_contents}`, `LuaBurner.{currently_burning, remaining_burning_fuel}`; `LuaInventory.{insert,
remove, get_insertable_count, is_empty, index}`; `LuaGameScript.get_entity_by_unit_number`; `LuaRecipe.{ingredients,
products, energy, categories (2.1: no single "category"), enabled}`, `LuaEntityPrototype.{crafting_categories,
collision_box, collision_mask}`; `LuaForce.research_queue` (writable, whole table).

0.5.0 additions, checked in `runtime-api.json` 2.1.25: `LuaItemStack.{import_stack(data) -> 0 ok | -1 ok with errors | 1 failed,
is_blueprint}`, `LuaItemCommon.{get_blueprint_entities() -> BlueprintEntity[]?, is_blueprint_setup}` (BlueprintEntity:
`entity_number, name, position, direction (only when not north), mirror, recipe (assembling-machine variant), items, tags,
wires...`), `LuaEntityPrototype.{items_to_place_this -> ItemToPlace[]{name,count}, burner_prototype, tile_width, tile_height,
type}`, `LuaEntity.{supports_direction, direction (writable), belt_to_ground_type, set_recipe}`, `LuaGameScript.create_inventory(size)`,
`LuaInventory.destroy`, `LuaSurface.{find_tiles_filtered{name, position, radius | area, limit}, can_place_entity}`,
`defines.build_check_type.manual`, `defines.direction` 16 values (north 0 ... northnorthwest 15).

0.4.0 additions, checked the same way: `LuaEntityPrototype.{vector_to_place_result, mineable_properties (MineableProperties
{minable, mining_time, products?, fluid_amount?, required_fluid?}), tile_width, tile_height}`, `LuaEntity.drop_position`,
`LuaSurface.{can_place_entity{name, position, direction, force, build_check_type}, find_entities_filtered{type = [..],
name = .., limit}}`, `LuaControl.{begin_crafting{count, recipe, silent?}, get_craftable_count(recipe), crafting_queue_size,
can_reach_entity, build_distance}`, `LuaInventory.get_insertable_count`; `defines.inventory` has `crafter_input/crafter_output`
(no furnace_source in 2.1). Read live over RCON on 2026-12-06 (game with mod 0.3.0, read-only `/sc`): both
`pcall(surface.can_place_entity, {...})` and the closure form work (the 0.3.0 diagnosis printed "error" for a plain
`false` because of `ok and false or "error"` — fixed); burner drill `vector_to_place_result = {-0.35, -1.3}`, drop_position of
a south drill at (-66,9) = (-65.65, 10.30); character build_distance 10, reach_distance 10, resource_reach_distance 2.7;
a furnace's inventory names `fuel, crafter_input, crafter_output, crafter_modules, -, burnt_result, -, crafter_trash`;
trees yield `wood` ×4, big-sand-rock `stone` 19..25, iron-ore `iron-ore` ×1 (mineable_properties.products).

## Mod 0.4.0 — UNVERIFIED in the game (the running game has 0.3.0; `spikes/game/spike11_macros.py` settles it)

- Every macro passed `tests/live/test_mod_macros.py` (lupa + mock: simulated walking, path answers, mining with depletion
  and inventory limits, crafting queue, size-aware can_place, refusal to build while paused) incl. failure paths
  (unreachable, no target, inventory full, missing items, blocked spot, no spot, partial line, cancel, supersede, timeout).
- Not proven in the engine: building inside `on_tick` while `tick_paused` with a clock.run step running (we lift the pause
  for the call and restore `ticks_to_run`); whether the character standing on a spot blocks `can_place_entity{manual}`
  (the macros step aside once, and drill_line skips such a candidate); `begin_crafting` of a recipe whose intermediates we
  pre-crafted (the engine might also queue its own); real mining/walking ticks per macro (spike 11 prints them).

## Mod 0.3.0 — UNVERIFIED in the game (the running game has 0.2.0; `spikes/game/spike10_builder.py` settles it)

- All new Lua passed `tests/live/test_mod_lua.py` (lupa + `mock_factorio.lua`, which now simulates walking per tick,
  path answers arriving later, try_again_later, no path, stuck -> one repath -> stuck, water clusters, conserved
  transfers, set_recipe refusals, research queue, resource reach, tree fallback). Engine behaviour is not proven:
  whether the pathfinder accepts the character's collision mask as given, path density/quality around the wreck,
  `p.selected = resource` vs `update_selected_entity`, whether `research_queue` adds prerequisites itself,
  `get_inventory_name` names on a furnace/drill (fallbacks: `get_fuel_inventory`/`get_output_inventory`), and
  water detection through `TileCollisionMask`.

## Mod 0.2.0 — verified reads in the game on 2026-12-06 (see spike-results.md); notes kept for history

- All 0.2.0 Lua passed `tests/live/test_mod_lua.py` (lupa Lua 5.2 + `tests/live/mock_factorio.lua`): compile, every
  new op, drill snapping, NO_RESOURCES diagnosis, alarms, watchdog edges. Engine behaviour is checked by
  `spikes/game/spike9_reads.py [--build]` after the game is restarted with the new mod.
- Burner drill (2x2) at (3,-3): integer coordinates ARE the correct grid for even sizes, so alignment alone does
  not explain the old `can_build_from_cursor=false`. Most likely cause: no ore under the drill. 0.2.0 now snaps
  any requested position and says why (`NO_RESOURCES` / `BLOCKED` / `CANNOT_BUILD`); spike 9 `--build` places a
  drill on ore and once off ore to settle it.
- `power.get`: which side of the electric statistics is production (assumed `output_counts`) and the J/tick unit.
- `get_alerts{}` shape on a real game; `on_entity_damaged` filter registration.

## UNVERIFIED until run in the game (0.1.0 list, historical — see spike-results.md for what passed)

- Lua has not run inside Factorio. Verifier pass: all 5 files compile under Lua 5.2 (the
  `lupa` package's `lua52` runtime, system Python), and `control.lua` was smoke-run against a
  hand-written mock of the API (ping, clock.*, state.summary, region.query incl. AREA_TOO_LARGE,
  act.walk to done and to STUCK, job.status/cancel, events.poll, save.checkpoint, debug.echo,
  BAD_REQUEST/BAD_JSON/UNKNOWN_OP). Mocks prove dispatch/encoding only, not engine behaviour.
- `/ab` custom command reachable over RCON on a GUI-hosted game; `rcon.print` output as the reply (spike 1).
- Commands executing while `tick_paused`; `on_tick` not firing while paused; `ticks_to_run` stepping exactly N ticks (spike 2).
- Whether `walking_state` must be re-set every tick (we do) and whether 8-way steering reaches targets
  without oscillation; STUCK thresholds (spike 3).
- Character mining via `update_selected_entity` + `mining_state` from a script command; item counting via
  `on_player_mined_item`; `can_reach_entity` as the reach rule for resources vs trees (spike 3).
- `cursor_stack.transfer_stack(inventory_stack)` + `can_build_from_cursor` + `build_from_cursor` + `clear_cursor`
  returning the remainder to the inventory (spike 3).
- `game.create_inventory` living in `storage` across save/load; `import_stack` codes; `build_blueprint` producing
  ghosts with `by_player` (spike 4). The spike builds its own blueprint string; the `version` packing is assumed.
- `server_save(name)` file naming/location and how long it takes (spike 7).
- Max RCON request/response size and whether Factorio echoes the empty-packet sentinel; until spike 8 says
  otherwise the gateway uses `sentinel=False` (single-packet replies). Large blueprint strings may need chunking.
  In sentinel mode an echo that arrives BEFORE any reply packet (a server that answers the empty packet
  at once but runs the command on a later tick) is not taken as the end marker; the client then returns
  the first reply packet and counts it in `RconClient.early_sentinels`, which spike 8 reports.
- `helpers.table_to_json` of an empty Lua table (`{}` vs `[]`) — consumers must accept both.
- `get_evolution_factor(surface)` on surfaces without enemies (wrapped in pcall).

## Mod 0.7.0 — defence additions (UNVERIFIED in the engine: `spikes/game/spike14_defence.py` settles it)

Covered by `tests/live/test_mod_defence.py` (lupa + mock) and the unchanged no-cheat grep in `test_mod_lua.py`.
No new op, no new way to touch items.

- **`macro.service{..., ammo:{item, per_turret}}`**: tops up the ammo slot of own `ammo-turret` entities (gun turrets) to
  `per_turret` from the character's inventory. Same route/walk/reach logic as fuel. The move is `ab_transfer.move`
  (audited, conserved; `transfer` events carry `inventory:"turret_ammo"`, the engine's inventory name; the role is looked up as
  `ammo` because `E.role_of` maps `*_ammo`). `item` must be an ammo-type item (`BAD_ARGS` otherwise). Only `ammo-turret`
  entities are targets (artillery turrets and vehicle ammo slots are not). `result` gains `ammo_added`, `turrets_served`;
  a Russian step is added when the magazines run out. Tops up TO `per_turret`, never above. World write: builder (or
  defence) + the single write lease, refused while the game is paused (daemon ACL, tested in `tests/live/test_attack.py`).
- **`base.summary{ammo_low?, types?}`**: `ammo_low[]` = own `ammo-turret` with fewer rounds than `ammo_low` (default 10),
  `{name, position, ammo}` sorted by ammo, at most 20; `ammo_low_total`, `ammo_low_threshold`. `types` (list of entity types)
  restricts the scan; the daemon polls `types:["ammo-turret"], radius:128` every ~30 s for the dashboard (`snapshot.ammo_low`,
  around the character only).
- **`enemies.scan`** adds `attack_groups[]` (+ `attack_groups_total`, `attack_groups_error`): enemy units within
  `min(radius,128)` of the centre, grouped by `LuaCommandable.parent_group.unique_id`; per group `{id, size, position, state
  (defines.group_state), command (defines.command), destination, toward_own}`; `toward_own` = the command's
  destination/target lies within 40 tiles of one of our entities. Sorted toward_own first, then size, at most 20 groups.
  **Verified: only against the mock** (API names checked against `runtime-api.json` 2.1.25: `LuaEntity.commandable`,
  `LuaCommandable.parent_group/command/state/position/unique_id`, `defines.group_state`, `defines.command`).
  **Not verified:** that `commandable` is populated for wandering or just-spawned units, which command types real attack
  groups carry (`attack_area`, `go_to_location`, `compound`?), that compound commands expose a usable destination
  (they do not: those groups show `toward_own=false`, `destination=nil`), and that a group in the `gathering` state has a
  position near the nest. Treat an empty list as "unknown", not as "safe"; `units_near` stays the reliable count.

## Mod 0.8.0 — anti-cheat (`scripts/ab_anticheat.lua`; UNVERIFIED in the engine, see "Live check")

Verified in `runtime-api.json` 2.1.25: events `on_console_command {command, parameters, player_index?}` ("regardless of it
being a valid command"; no player_index = RCON / server console), `on_player_toggled_map_editor`,
`on_player_controller_changed`, `on_player_cheat_mode_enabled`, `on_runtime_mod_setting_changed`;
`LuaPlayer.set_controller{type, character}`, `LuaControl.cheat_mode` (read/write), `LuaPlayer.get_associated_characters`,
`LuaGameScript.console_command_used`, `LuaGameScript.print`, `settings.global[name].value`.

**Prevented (reverted, mode "block")**: player in editor or god controller -> `set_controller{character}` back to the
character (last one seen under the character controller, else `p.character`, else first associated character; if none:
incident has `neutralised=false`, `reason`); `cheat_mode` true -> set false. Checked on the state events, on every
`on_console_command`, every 60 ticks, and on every `events.poll` / `integrity.get` (so also while paused).

**Only detected (cannot be prevented by a mod)**: Lua commands `/c /command /sc /silent-command /mc /measured-command`
(the engine runs them; `on_console_command` is an observer and cannot cancel; their effects are NOT undone), `/editor`
and `/cheat` as commands (the resulting state is reverted, the command is recorded), RCON/server-console Lua commands
(player `<rcon>`), `game.console_command_used` turning true (also catches commands from before the mod; recorded once
as `console_command_used` unless a Lua command was already seen). Research changed by script is not separately
detectable (the Lua command that did it is flagged). `/ab` is never flagged.

**Record**: `storage.ab.integrity` = `{tainted, first_taint_tick, count, incidents (cap 200), ...}`, never cleared. Each
incident pushes event `integrity.cheat` into the ring: `{severity:"critical", msg:"Чит-команда: <player> /c ...",
player, kind, command, parameters, mode, count}` and a red Russian chat line to all players. Incident `kind`: `lua_command`,
`cheat_command:editor|cheat`, `editor`, `god`, `cheat_mode`, `console_command_used`, `anticheat_setting_changed`.

**Setting** `agent-bridge-anticheat-mode` (runtime-global string, `block` default / `record`). An admin can change it in
the mod settings; switching to `record` is itself recorded (taints). Host should set "Allow Lua commands: No".

**Live check needed**: (1) whether `on_console_command` fires before or after the command's effect; (2) `p.character`
while in editor (the mod does not rely on it); (3) `set_controller` back from editor/god; (4) that `/ab` over RCON does
not set `game.console_command_used`; (5) the daemon ACL (`live/acl.py`) must list `integrity.get` as a read op.

## Mod 0.8.1 — vision reads (`scripts/ab_view.lua`; UNVERIFIED in the engine, see "Live check")

Owner's rule: taking a screenshot and reading coordinates are allowed and are NOT cheating; they work only through our own
`/ab` command (never `/c` or `/sc`), which the anti-cheat exempts (`tests/live/test_mod_view.py` proves no incident, no
taint, no `integrity.*` event). Both ops are reads for every role, no lease.

Verified in `runtime-api.json` 2.1.25: `LuaGameScript.take_screenshot{surface, position, resolution (TilePosition, x = width),
zoom, show_entity_info, show_gui, anti_alias, daytime, path, ...}` (supports `.png`; folders under `script-output` are created);
`LuaSurface.find_entities_filtered{area | position+radius, force (ForceSet), type, name, limit}`.

- **Headless:** the docs say "If Factorio is running headless, this function will do nothing". On a dedicated/headless
  server `view.screenshot` returns ok but no file appears. The mod cannot detect that; the daemon endpoint then answers 504.
- **Where the file lands:** `%APPDATA%\Factorio\script-output\agent-bridge\shots\<tick>-<name>.png` (the game that renders
  it, i.e. the GUI client hosting the game). No `player` is passed: the engine uses the local player's view settings.
  The same tick and name overwrite the file. The file is written by the renderer a little after the command returns.
- **Daemon:** `GET /api/integrity` -> `{ok, tick, result}` (`integrity.get`). `GET /api/screenshot?x=&y=&zoom=&w=&h=` (+ `surface`,
  `name`, `daytime`, `info`) calls `view.screenshot`, waits (<=10 s) for the file to appear and stop growing, and serves it as
  `image/png` (headers `X-Screenshot-Path`, `X-Game-Tick`). The path from the mod is checked by
  `factoriod/api/screenshots.py` `safe_shot_path`: must be exactly `agent-bridge/shots/<file>.png`, no `..`/`.`/empty parts,
  no absolute path, drive letter or backslash, and after `resolve()` (symlinks followed) still inside `script-output`
  and inside `agent-bridge/shots`; otherwise 502. Root = `%APPDATA%\Factorio\script-output`, override with env
  `FACTORIO_SCRIPT_OUTPUT` or `create_app(script_output=...)`. 503 without `--live`, 400 for a mod error, 504 when no file.
- ACL: `integrity.get`, `view.screenshot`, `view.coords` are in `live/acl.py` READ_EXACT; gateway op list updated.

**Live check needed:** (1) the PNG really appears in script-output with the expected framing on a GUI-hosted game, also while
`tick_paused` (the docs say requests are processed between update and render; `force_render` is NOT set);
(2) `zoom`/`resolution` look right (zoom 0.3 at 1920x1080 ~ 100x57 tiles?); (3) `/ab view.*` over RCON does not touch
`game.console_command_used`; (4) `find_entities_filtered` with `force="player"` and `limit` on a big base is fast enough.
