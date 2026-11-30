@AGENTS.md

## Claude Code Workflow Rules
- **Upstream pin:** STK 1.5 SVN rev 18627 at `../stk-code`. Cite `file:line` for every physics/gameplay constant; never tune physics by feel.
- **Rojo is source of truth:** Never edit synced `.lua` scripts inside Roblox Studio via MCP `multi_edit`. Always edit files on disk in `C:\dev\openkart` so Rojo syncs cleanly.
- **Observable verification required:** After fixes, run `stylua`, `selene`, `luau-lsp`, `lune`, and `rojo build`. For visual/runtime/camera bugs, verify live via Studio MCP (`start_stop_play`, `execute_luau` telemetry/property dumps, `get_console_output`, `screen_capture`).
- **Auto-commit & push:** Once a task is complete and all checks + runtime verification pass, stage only the task's files, commit with a concise message, and `git push` automatically (never force-push, never commit binary `.rbxl` or temp telemetry files unless asked).
- **Token discipline:** Read targeted line ranges rather than full dumps of `KartSolver.lua`, `GreyboxKartServer.lua`, `GreyboxKartClient.client.lua`, or `GameHud.client.lua`.

## Active Context (Current Open Issues)
1. **Kart-kart penetration at high speed** — move resolution after `KartSolver.step`, split geometry/velocity (iterated) from effects (once), ensure client uses authoritative same-tick states.

- Never open `types/globalTypes.d.luau`, `.rbxl` files, or `build/` with the `Read` tool (only pass them to `luau-lsp` or `rojo` CLI commands when needed).
- **Automated AI playtesting:** During Studio MCP playtests (`start_stop_play`), do not stop at idle spawn checks—start a race with AI karts active (or drive/attach AI control via `execute_luau`) so karts are actually moving, drifting, boosting, and colliding while you collect `execute_luau` telemetry and `screen_capture` evidence.