#!/bin/bash
# Keep the Bluetooth adapter powered, pairable and discoverable at all times, so a
# device can pair without first opening a menu. BlueZ has no config key for
# "discoverable on boot", so main.conf removes the timeouts and a oneshot unit
# switches discoverable on whenever bluetooth.service (re)starts.
set -euo pipefail

conf=/etc/bluetooth/main.conf
if [[ ! -f "$conf" ]] || ! command -v bluetoothctl >/dev/null; then
    echo "BlueZ is not installed; skipping Bluetooth setup." >&2
    exit 0
fi

# set_key <key> <value>: uncomment or replace "<key> = ..." in place.
set_key() {
    if sudo grep -qE "^#?\s*$1\s*=" "$conf"; then
        sudo sed -i -E "0,/^#?\s*$1\s*=.*/s//$1 = $2/" "$conf"
    else
        echo "BlueZ config has no $1 entry; add it under the right section by hand." >&2
    fi
}
set_key DiscoverableTimeout 0
set_key PairableTimeout 0
set_key AlwaysPairable true
set_key AutoEnable true

sudo tee /etc/systemd/system/bluetooth-discoverable.service >/dev/null <<'EOF'
[Unit]
Description=Keep Bluetooth discoverable and pairable
After=bluetooth.service
PartOf=bluetooth.service

[Service]
Type=oneshot
# The adapter registers a moment after bluetoothd starts; wait for it.
ExecStart=/bin/sh -c 'for i in $(seq 30); do bluetoothctl show 2>/dev/null | grep -q "Powered: yes" && break; sleep 1; done; bluetoothctl pairable on && bluetoothctl discoverable on'

[Install]
WantedBy=bluetooth.service
EOF

sudo systemctl daemon-reload
sudo systemctl enable bluetooth.service bluetooth-discoverable.service
sudo systemctl restart bluetooth.service
