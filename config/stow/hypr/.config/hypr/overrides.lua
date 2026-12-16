-- Personal overrides run last on every reload.
-- Use hl.config(...) for settings and o.rebind(...) to replace default shortcuts.

-- Keyflow emits US-layout keycodes (e.g. Shift+2 for @); a gb layout breaks its symbols.
hl.config({ input = { kb_layout = "us" } })

-- Workspaces 1-3 are for terminals and 4 is Chrome's; every other app is sent elsewhere.
-- Web apps are chrome-<site>-Default, so only the browser itself lands on 4.
o.window("^google-chrome$", { workspace = "4" })
o.window("^Surfshark$", { workspace = "5 silent" })
o.window("^[Ss]potify$", { workspace = "5 silent" })
o.window("^(org\\.mozilla\\.)?[Tt]hunderbird$", { workspace = "5 silent" })
o.window("^(org\\.kde\\.kdenlive|kdenlive)$", { workspace = "6 silent" })
o.window("^(com\\.obsproject\\.Studio|obs)$", { workspace = "6 silent" })
o.window("^[Bb]lender$", { workspace = "6 silent" })

o.rebind("SUPER + SPACE", "Apps", "omarchy-shell omarchy.dock apps")
o.rebind("SUPER + U", "Focus on above window", hl.dsp.focus({ direction = "u" }))
o.rebind("SUPER + TAB", "Next workspace", hl.dsp.focus({ workspace = "m+1" }))
o.rebind("SUPER + SHIFT + TAB", "Previous workspace", hl.dsp.focus({ workspace = "m-1" }))

-- Direct app keys. Keyflow's Win layer (hold Super) turns a physical key into a
-- numpad key that nothing else uses; Hyprland binds SUPER + that keycode.
-- Each app is focused when open and launched when not.
local tmux = [[omarchy-launch-or-focus kitty "uwsm-app -- kitty -e sh -c 'tmux attach || tmux new -s Work'"]]
local browser = [[sh -c 'b=$(omarchy-cmd-default-browser); exec omarchy-launch-or-focus "${b%.desktop}" omarchy-launch-browser']]
o.bind("SUPER + code:104", "Terminal (kitty)", [[uwsm-app -- kitty --directory="$(omarchy-cmd-terminal-cwd)"]]) -- Enter → KP_Enter
o.bind("SUPER + code:80", "Focus or launch browser", browser)                     -- C → KP_8
o.bind("SUPER + code:81", "Focus or launch tmux", tmux)                           -- N → KP_9
o.bind("SUPER + code:90", "Focus or launch Thunderbird", "omarchy-launch-or-focus thunderbird") -- , → KP_0
o.bind("SUPER + code:82", "Focus or launch Spotify", { omarchy = "spotify" })   -- P → KP_Minus
o.bind("SUPER + code:63", "Focus or launch editor", { tui = "nvim", focus = true }) -- W → KP_Asterisk

-- Cycle workspace layouts between tiling and scrolling only, never floating.
local layout_toggle = [[sh -c '[ "$(omarchy-hyprland-workspace-layout-current)" = scrolling ] && exec omarchy-hyprland-workspace-layout-toggle back || exec omarchy-hyprland-workspace-layout-toggle']]
o.rebind("SUPER + ALT + L", "Toggle workspace layout", layout_toggle)

-- Home-row workspaces: N E I L are 1-4; with Shift they move the window there.
for workspace, key in ipairs({ "N", "E", "I", "L" }) do
  o.rebind("SUPER + " .. key, "Switch to workspace " .. workspace, o.workspaces.focus(workspace))
  o.rebind("SUPER + SHIFT + " .. key, "Move window to workspace " .. workspace, o.workspaces.move_window(workspace))
end
