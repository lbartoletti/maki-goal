# maki-goal

A Lua plugin pack for maki (`goal`). It loads through the maki pack
system and keeps this feature outside maki core.

## Code guidelines

- One canonical source per file: `plugin/` entrypoints, `lua/` modules.
- Keep `plugin.toml` permissions aligned with the Lua declaration.
- Pure decision logic lives in `lua/*_core.lua` (no maki calls) so the
  spec can drive it without a host.
- Never copy sources between directories by hand; edit the canonical
  file only.

## Testing

- `just test` — Lua spec (`tests/spec.lua` via `maki.test_helpers`
  when run inside maki, or plain lua with the stub in tests/).
- Host-level: `PluginHost::load_package` from the maki tree.

## Documentation

The README is the canonical home for installation and usage instructions.
