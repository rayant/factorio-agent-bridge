# Mod portal page (mods.factorio.com) — text to paste

**Summary** (one line, the portal's "Summary" field):

> Lets AI agents play Factorio as an ordinary player over RCON: one /ab JSON command, fair play (no spawning, no teleport) and cheat detection.

**Category:** Utilities · **License:** MIT · **Source:** https://github.com/rayant/factorio-agent-bridge

**Description** (the portal's "Information" tab, markdown):

---

Agent Bridge lets an AI agent — or any program — play Factorio 2.1 + Space Age through RCON as an ordinary player
character. Everything goes through one command, `/ab <json>`:

- **Reads**: world summary, inventory, entities, belts, research, production flows, power, enemies, resources, screenshots.
- **Character actions** that run tick by tick: walk, mine, craft (in parallel, like a player), build from the inventory, move items between inventories.
- **Macros**: gather, place, drill lines, belts with path-finding, blueprints, servicing machines (fuel, ammo, output).
- **An event buffer** for the controlling program, and an in-game **"Agents" panel** under the minimap showing what the character is doing.

**Fair play by design.** The mod never spawns items, never teleports and never calls `create_entity`: buildings are
placed from the character's inventory, and items move only between real inventories.

**Anti-cheat.** Lua console commands, the map editor, god mode and `/cheat` are detected and permanently recorded
(`integrity.get`); in the default `block` mode the editor, god mode and cheat mode are reverted. For a fair run set the
host option "Allow Lua commands" to *No*.

**Multiplayer.** Install it on the host and on every player; players joining a game download it automatically.

Every op and its reply format: [docs/ops.md](https://github.com/rayant/factorio-agent-bridge/blob/main/docs/ops.md).

Unofficial fan mod, not affiliated with or endorsed by Wube Software; contains no game assets.

---

## Upload checklist

1. Sign in at https://mods.factorio.com with the account named in `info.json` → `author` (`rayant`).
2. *Upload new mod* → choose `agent-bridge_<version>.zip` from the GitHub release (built by `tools/build_zip.sh`).
3. Paste the summary and description above, pick the category and license, set the source URL.
4. Later versions: *Edit* → *Upload new version* with the next zip; the portal reads `changelog.txt`.
