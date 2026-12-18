-- Desk, left to right: Lenovo landscape | Lenovo portrait | laptop, all at 1.6.
-- Matched by description, not port, since the dock renames its connectors.
-- Positions are logical pixels: 2560/1.6 = 1600, then the portrait 1440/1.6 = 900.
hl.monitor({ output = "desc:Lenovo Group Limited LEN P27h-10 0x38565A4C", mode = "2560x1440@59.95", position = "0x0", scale = 1.6 })
hl.monitor({ output = "desc:Lenovo Group Limited LEN P27h-10 0x01010101", mode = "2560x1440@59.95", position = "1600x0", scale = 1.6, transform = 3 })
hl.monitor({ output = "desc:AU Optronics 0x20ED", mode = "preferred", position = "2500x0", scale = 1.6 })

-- The panel's saved choices would win on the next hotplug; keep this file in charge.
-- The panel would also round GDK_SCALE up to 2, doubling XWayland apps.
omarchy_monitor_panel_settings = false
hl.env("GDK_SCALE", "1")

hl.config({
  general = {
    gaps_in = 0,
    gaps_out = 0,
    border_size = 0,
  },
})
