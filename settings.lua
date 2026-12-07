-- Runtime-global mod setting: what the anti-cheat does when it detects a cheat.
-- "block" (default): record + revert (cheat_mode off, editor/god controller back to the character).
-- "record": record only.
data:extend({
  {
    type = "string-setting",
    name = "agent-bridge-anticheat-mode",
    setting_type = "runtime-global",
    default_value = "block",
    allowed_values = {"block", "record"},
    order = "a",
  },
})
