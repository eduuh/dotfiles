#!/usr/bin/env bash
# Guarded Linux Keyflow install (Keyflow only — no Kanata).
#
#   sudo bash ~/.config/keyflow/install-linux.sh [/dev/input/by-path/…-event-kbd]
#
# Installs the keyflow.service from the keyflow checkout, arms a 180s rollback timer,
# starts Keyflow and enables it at boot ONLY after you confirm typing works.
# config.linux.json is the Eduuh-DH layout with Enter kept as Enter (the Windows
# fixture maps Enter→RightShift, which breaks Linux password prompts).
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo bash $0"; exit 1; }

USER_NAME="${SUDO_USER:-}"
[[ -n "$USER_NAME" && "$USER_NAME" != root ]] || { echo "Run via sudo from your own account."; exit 1; }
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)

SRC="$USER_HOME/projects/worktree/keyflow/main"
BIN="$SRC/builds/Linux-Release/release/bin/keyflow"
CFG="$USER_HOME/.config/keyflow/config.linux.json"
# Default: the laptop's built-in keyboard. Pass a stable by-id/by-path *-event-kbd to override.
DEV="${1:-/dev/input/by-path/platform-i8042-serio-0-event-kbd}"

if [[ ! -x "$BIN" ]]; then
    echo "Keyflow is not built yet. As $USER_NAME (not root), run:"
    echo "  cd $SRC && cmake -S . -B builds/Linux-Release -DCMAKE_BUILD_TYPE=Release && cmake --build builds/Linux-Release --target keyflow"
    exit 1
fi
for f in "$CFG" "$DEV"; do [[ -e "$f" ]] || { echo "Missing: $f"; exit 1; }; done

if [[ -e /etc/systemd/system/keyflow.service ]]; then
    echo "→ keyflow.service already installed — skipping install."
else
    echo "→ Installing Keyflow service…"
    python3 -I "$SRC/scripts/linux/install.py" --binary "$BIN" --config "$CFG" --device "$DEV"
    systemctl daemon-reload
fi

echo "→ Arming 180s rollback timer…"
systemctl stop keyflow-trial-rollback.timer keyflow-trial-rollback.service 2>/dev/null || true
systemctl reset-failed keyflow-trial-rollback.timer keyflow-trial-rollback.service 2>/dev/null || true
systemd-run --unit=keyflow-trial-rollback --on-active=180s \
    --timer-property=AccuracySec=1s /usr/local/lib/keyflow/rollback
systemctl is-active --quiet keyflow-trial-rollback.timer || { echo "Rollback timer not active — aborting."; exit 1; }

echo "→ Release all keys. Starting Keyflow in 3s…"
sleep 3
systemctl start keyflow.service
if ! systemctl is-active --quiet keyflow.service; then
    echo "✗ keyflow.service failed to start:"; journalctl -u keyflow.service -n 20 --no-pager
    exit 1
fi

echo ""
echo "Keyflow is running. Test typing now (Colemak-DH, Enter, CapsLock=Shift, Alt layers)."
echo "If anything is wrong: press Ctrl+Escape, or just wait — rollback fires in ~3 minutes."
echo ""
read -r -t 150 -p "Type yes + Enter to keep Keyflow and enable it at boot: " ans || ans=""
if [[ "$ans" == "yes" ]]; then
    systemctl stop keyflow-trial-rollback.timer keyflow-trial-rollback.service 2>/dev/null || true
    systemctl enable keyflow.service
    echo "✓ Keyflow enabled at boot. Reboot when convenient to confirm it starts before login."
else
    echo "Not confirmed — leaving the rollback timer to restore your raw keyboard."
fi
