#!/bin/zsh

install_yay() {
    if command -v yay &> /dev/null; then
        echo "Yay AUR helper is already installed."
        return 0
    fi

    echo "Installing Yay AUR helper..."
    if ! sudo pacman -S --needed --noconfirm git base-devel; then
        track_failure "pacman" "Failed to install git and base-devel"
        return 0
    fi

    if ! git clone https://aur.archlinux.org/yay.git /tmp/yay; then
        track_failure "yay" "Failed to clone yay repository"
        return 0
    fi

    cd /tmp/yay
    if ! makepkg -si --noconfirm; then
        cd - > /dev/null
        rm -rf /tmp/yay
        track_failure "yay" "Failed to build and install yay"
        return 0
    fi
    cd - > /dev/null
    rm -rf /tmp/yay
    echo "Yay AUR helper installed successfully."
}

install_common_packages_arch() {
    echo "Installing common packages..."

    for pkg in "${common_software[@]}"; do
        if ! yay -Qi "$pkg" &> /dev/null; then
            echo "Installing $pkg..."
            if ! yay -S --noconfirm "$pkg"; then
                track_failure "yay" "Failed to install: $pkg"
            fi
        else
            echo "$pkg is already installed."
        fi
    done
}

setup_surfshark_linux() {
    if ! command -v surfshark &> /dev/null; then
        # The package install above already tracked its own failure (often a network that
        # blocks surfshark.com); don't report the same root cause twice.
        echo "Surfshark not installed — skipping service setup."
        return 0
    fi

    if systemctl is-enabled --quiet surfsharkd2.service &&
        systemctl is-active --quiet surfsharkd2.service; then
        return 0
    fi

    if ! { sudo systemctl daemon-reload &&
        sudo systemctl enable --now surfsharkd2.service; }; then
        track_failure "surfshark" "Failed to enable the Surfshark service"
    fi
}

setup_displaylink_linux() {
    if ! pacman -Qi displaylink &> /dev/null; then
        echo "DisplayLink not installed — skipping service setup."
        return 0
    fi

    if systemctl is-enabled --quiet displaylink.service &&
        systemctl is-active --quiet displaylink.service; then
        return 0
    fi

    if ! sudo systemctl enable --now displaylink.service; then
        track_failure "displaylink" "Failed to enable the DisplayLink service"
    fi
}

setup_tailscale_linux() {
    if ! command -v tailscale &> /dev/null; then
        echo "Tailscale not installed — skipping service setup."
        return 0
    fi

    if ! { systemctl is-enabled --quiet tailscaled.service &&
        systemctl is-active --quiet tailscaled.service; }; then
        if ! sudo systemctl enable --now tailscaled.service; then
            track_failure "tailscale" "Failed to enable the tailscaled service"
            return 0
        fi
    fi

    # Omarchy's ufw denies incoming by default, which blocks anything served to the
    # tailnet (Tailscale SSH is handled by tailscaled itself). ufw skips an existing rule.
    if command -v ufw &> /dev/null && ! sudo ufw allow in on tailscale0 > /dev/null; then
        track_failure "tailscale" "Failed to allow tailscale0 through ufw"
    fi

    # Tailscale SSH: other tailnet machines log in with tailnet identity, no keys.
    # The pref only sticks once logged in (`tailscale up`), so skip until then.
    if ! tailscale status --json 2>/dev/null | grep -q '"BackendState": "Running"'; then
        echo "Tailscale not logged in — run 'omarchy install service tailscale'; skipping SSH."
        return 0
    fi
    tailscale debug prefs 2>/dev/null | grep -q '"RunSSH": true' && return 0
    if ! sudo tailscale set --ssh; then
        track_failure "tailscale" "Failed to enable Tailscale SSH"
    fi
}

remove_helium_browser() {
    if yay -Qi helium-browser-bin &> /dev/null; then
        yay -Rns --noconfirm helium-browser-bin || return 1
    fi
    rm -rf "$HOME/.config/net.imput.helium" "$HOME/.cache/net.imput.helium"
    [[ -L "$HOME/.config/helium-browser-flags.conf" ]] && rm "$HOME/.config/helium-browser-flags.conf"
    return 0
}

# Google Chrome is the only browser; web apps and the default browser both use it.
remove_other_browsers() {
    local pkg
    for pkg in chromium firefox; do
        if yay -Qi "$pkg" &> /dev/null; then
            yay -Rns --noconfirm "$pkg" || return 1
        fi
    done
}

setup_default_browser() {
    command -v google-chrome-stable &> /dev/null || return 1
    # Omarchy's desktop-specific handlers route through its browser launcher.
    # Set the underlying browser without replacing those routing entries.
    env -u BROWSER XDG_CURRENT_DESKTOP= xdg-settings set default-web-browser google-chrome.desktop
}

install_arch_specific_packages() {
    echo "Installing Arch-specific packages..."

    local arch_packages=(
        man-db man-pages libsecret acpi d2 bat lua curl 1password 1password-cli surfshark-client gcc python
        bubblewrap socat strace shfmt
        podman icu krb5 openssl zlib
        kdenlive obs-studio thunderbird claude-desktop blender uv
        t3code-bin           # T3 Code: desktop GUI for coding agents
        winbox               # MikroTik RouterOS GUI configurator (native WinBox 4)
        sops age             # encrypted secrets in the homelab repo
        gitleaks             # secret scan in the homelab pre-commit hook
        kubectl talosctl fluxcd  # Talos cluster + Flux GitOps
        wl-clipboard xclip   # clipboard provider for nvim's unnamedplus
        displaylink          # ThinkPad Hybrid USB-C dock monitors (pulls evdi-dkms)
        google-chrome
        tailscale            # mesh VPN between my machines
        syncthing            # screenshots -> homelab Immich (.bin/screenshots-sync)
    )

    for pkg in "${arch_packages[@]}"; do
        if ! yay -Qi "$pkg" &> /dev/null; then
            echo "Installing $pkg..."
            if yay -S --noconfirm "$pkg"; then
                continue
            fi
            # Omarchy pins pacman to a snapshot mirror that can drop files its
            # database still lists (d2 404'd). mise fetches upstream releases.
            if command -v mise &> /dev/null && mise registry "$pkg" &> /dev/null \
                && mise use -g "$pkg@latest"; then
                echo "Installed $pkg via mise instead."
            else
                track_failure "yay" "Failed to install: $pkg"
            fi
        else
            echo "$pkg is already installed."
        fi
    done

    setup_surfshark_linux
    setup_displaylink_linux
    setup_tailscale_linux
    run_or_track "helium" remove_helium_browser
    run_or_track "other-browsers" remove_other_browsers
    run_or_track "default-browser" setup_default_browser
    run_or_track "screenshots-sync" "$HOME/.bin/screenshots-sync"
}

install_rscode() {
    if pacman -Q rscode &> /dev/null && [[ "$(pacman -Q rscode | awk '{print $2}')" == "${RSCODE_VERSION}"-* ]]; then
        echo "RSCode ${RSCODE_VERSION} is already installed."
        return 0
    fi

    # Upstream's own package: the AUR `rscode` compiles from source and `rscode-bin` is orphaned.
    local arch sha
    case "$(uname -m)" in
        x86_64)  arch=x64;   sha="$RSCODE_SHA256_X64" ;;
        aarch64) arch=arm64; sha="$RSCODE_SHA256_ARM64" ;;
        *) track_failure "rscode" "Unsupported architecture: $(uname -m)"; return 1 ;;
    esac
    local asset="RSCode-${RSCODE_VERSION}-linux-${arch}.pacman"
    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    echo "Installing RSCode ${RSCODE_VERSION}..."
    if ! curl -fL "https://github.com/rokartur/rscode/releases/download/v${RSCODE_VERSION}/${asset}" -o "$tmpdir/$asset"; then
        track_failure "rscode" "Failed to download $asset"
        return 1
    fi
    if ! echo "$sha  $tmpdir/$asset" | sha256sum -c --quiet -; then
        track_failure "rscode" "Checksum mismatch for $asset"
        return 1
    fi
    sudo pacman -U --noconfirm --needed "$tmpdir/$asset" || {
        track_failure "rscode" "Failed to install $asset"
        return 1
    }
}

setup_arch() {
    install_nvm
    install_neovim
    install_fzf

    install_lazygit
    install_rscode
    install_claude_code
    install_copilot_cli
    install_playwright
    setup_python
    # setup_symlinks is NOT called here any more: it is its own step_always in
    # setup.sh, so a failure in this function can no longer cost every symlink.
}
