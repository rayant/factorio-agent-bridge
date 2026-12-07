# Agent Bridge — a Factorio mod for AI agents

Lets an AI agent (or any program) play Factorio 2.1 + Space Age through RCON, as an ordinary player character:
one command, `/ab <json>`, with reads (world, inventory, entities, belts, screenshots), character actions
that run tick by tick, macros (gather, place a blueprint, service machines) and an event buffer.

**Fair play by design.** The mod never spawns items, never teleports and never calls `create_entity`:
buildings are placed from the character's inventory and items move only between real inventories.
It also detects cheating (see *Anti-cheat* below), so a run that used cheats is permanently marked.

## Install

1. Download this repository as a zip, or clone it into your Factorio `mods` folder as `agent-bridge`.
2. Enable **Agent Bridge** in *Mods*. Requires the `space-age` mod (Factorio 2.1).
3. Start the game with RCON enabled, e.g. a headless server:
   `factorio --start-server <save> --rcon-bind 127.0.0.1:27015 --rcon-password <password>`.
   Keep RCON bound to `127.0.0.1`: the password is all that protects it.
4. Send `/ab {"op":"ping"}` over RCON. Every op and its reply format is in [`docs/ops.md`](docs/ops.md).

## Anti-cheat (0.8.0)

The mod watches for cheating and keeps a permanent record (`integrity.get` op, `integrity.cheat` events,
red chat message to everyone).

| What | Prevented | Detected |
|------|-----------|----------|
| Lua commands (`/c`, `/sc`, `/command`, `/silent-command`, `/measured-command`) | no (the engine runs them before a mod can react) | yes, from players and RCON |
| `/editor`, map editor, god controller | yes, in `block` mode the player is put back on their character | yes |
| `/cheat`, `cheat_mode` | yes, in `block` mode it is switched off | yes |
| `game.console_command_used` | no | yes |

Effects of a Lua command are not undone: a run with any incident is "tainted" and stays tainted.
`/ab` is never flagged.

Mod setting `agent-bridge-anticheat-mode` (runtime-global): `block` (default, revert + record) or `record` (record only).
Admins can change it in game; switching it to `record` is recorded too.

**Recommended host setting: "Allow Lua commands: No"** (multiplayer host settings). This is the only way to actually stop
Lua commands. "Admins only" still lets every admin cheat, and editor promotes players to admin.

## Vision reads (0.8.1)

`view.screenshot` (game.take_screenshot into `script-output/agent-bridge/shots/`, nothing on a headless server) and `view.coords` (bounded entity list). Both are reads through `/ab`, so they are never flagged. See [`docs/ops.md`](docs/ops.md).

## Not affiliated

This is an unofficial fan mod. Factorio is a trademark of Wube Software; this project is not affiliated with or
endorsed by Wube Software and contains no game assets.

## License

MIT — see [LICENSE](LICENSE).
