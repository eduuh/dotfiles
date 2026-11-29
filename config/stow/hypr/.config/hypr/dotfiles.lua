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
