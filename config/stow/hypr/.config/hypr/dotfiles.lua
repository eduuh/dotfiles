dofile((os.getenv("OMARCHY_PATH") or "/usr/share/omarchy") .. "/default/hypr/bootstrap.lua")

require("default.hypr.omarchy")
require("hypr.monitors")
require("hypr.input")
require("hypr.bindings")
require("hypr.looknfeel")
require("hypr.autostart")

-- Never let a workspace enter the floating layout. Wrapped before toggles loads
-- the saved layouts, so a saved or menu-chosen "floating" comes back as tiling.
require("default.hypr.workspace-modes")
local workspace_mode = o.workspace_mode
function o.workspace_mode(spec)
  if spec.mode == "floating" then spec.mode = "dwindle" end
  if spec.default == "floating" then spec.default = "dwindle" end
  return workspace_mode(spec)
end

require("default.hypr.toggles")

-- Never float windows: tile everything, overriding Omarchy's app float rules,
-- and drop the float toggle and pop-out keys. Overrides load after, so a
-- personal float rule there still wins for that one app.
o.window(".*", { tile = true })
hl.unbind("SUPER + T")
hl.unbind("SUPER + O")

-- Personal settings win over Omarchy defaults, theme and saved toggles.
require("hypr.overrides")

-- Per-machine settings: hypr/machines/<hostname>.lua, when it exists, runs last.
local hostname_file = io.open("/etc/hostname", "r")
local host = hostname_file and hostname_file:read("l")
if hostname_file then hostname_file:close() end
local machine_file = host and os.getenv("HOME") .. "/.config/hypr/machines/" .. host .. ".lua"
local machine = machine_file and io.open(machine_file, "r")
if machine then
  machine:close()
  dofile(machine_file)
end
