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

-- Only tiled or fullscreen windows: last, so no float rule, Omarchy's or ours,
-- wins. The float toggle and pop-out keys go too; fullscreen keys stay.
o.window(".*", { tile = true })
-- Tag rules apply once the tag lands, after the one above: tile those tags too.
for tag in pairs(o.floating_apps.tags) do
  o.window({ tag = tag }, { tile = true })
end
hl.unbind("SUPER + T")
hl.unbind("SUPER + O")
