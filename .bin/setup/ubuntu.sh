#!/bin/zsh

update_system() {
    echo "Updating package list and upgrading installed packages..."
    if ! sudo apt-get update -y; then
        track_failure "apt" "Failed to update package list"
    fi
    if ! sudo apt-get upgrade -y; then
        track_failure "apt" "Failed to upgrade packages"
    fi
    # Debian 13 dropped it; it is only here for Ubuntu's PPAs.
    if [[ "$(detect_distro)" != debian ]] && ! sudo apt-get install software-properties-common -y; then
        track_failure "apt" "Failed to install software-properties-common"
    fi
}

install_common_packages() {
    echo "Installing common packages..."

    local packages=(
        "${common_software[@]}" build-essential python3-venv bubblewrap socat strace shfmt
        podman uidmap slirp4netns fuse-overlayfs
        libicu-dev libkrb5-3 libssl-dev zlib1g
    )
    for pkg in "${packages[@]}"; do
        if ! dpkg -s "$pkg" &> /dev/null; then
            echo "Installing $pkg..."
            if ! sudo apt-get install -y "$pkg"; then
                track_failure "apt" "Failed to install: $pkg"
            fi
        else
            echo "$pkg is already installed."
        fi
    done
}

install_ubuntu_specific_packages() {
    echo "Installing Ubuntu-specific packages..."

    local ubuntu_packages=(
        manpages-dev man-db
        libsecret-1-dev libgbm-dev
        libreadline-dev  # lazy.nvim builds its own Lua 5.1 for rest.nvim
        # libicu for .NET tools. The Dev Tunnels CLI (workspan's tunnel mesh) dies at start with
        # "Couldn't find a valid ICU package" without it; libicu-dev pulls the right libicuNN.
        libicu-dev
    )
    # Debian ships it in non-free, which is off by default.
    [[ "$(detect_distro)" == debian ]] || ubuntu_packages+=(manpages-posix-dev)
    # HEADLESS comes from the prep marker.
    if [[ "${HEADLESS:-false}" == "true" ]]; then
        ubuntu_packages+=(default-jre-headless)
    else
        ubuntu_packages+=(
            gnome-keyring default-jre
            # Clipboard bridge. nvim sets clipboard=unnamedplus, which silently drops
            # every yank unless a provider exists; under WSLg wl-copy/wl-paste sync
            # both ways with the Windows clipboard. xclip is the X11 fallback.
            wl-clipboard xclip
        )
    fi

    for pkg in "${ubuntu_packages[@]}"; do
        if ! dpkg -s "$pkg" &> /dev/null; then
            echo "Installing $pkg..."
            if ! sudo apt-get install -y "$pkg"; then
                track_failure "apt" "Failed to install: $pkg"
            fi
        else
            echo "$pkg is already installed."
        fi
    done

    if [[ "${SETUP_PYTHON:-0}" == "1" ]]; then
        if ! grep -q "deadsnakes/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null; then
            echo "Adding deadsnakes PPA for Python versions..."
            if ! sudo add-apt-repository ppa:deadsnakes/ppa -y; then
                track_failure "apt" "Failed to add deadsnakes PPA"
            fi
        else
            echo "deadsnakes PPA already added."
        fi

        if ! dpkg -s python3.10 python3.10-venv &> /dev/null; then
            echo "Installing Python 3.10 + venv..."
            if ! sudo apt-get install -y python3.10 python3.10-venv; then
                track_failure "python" "Failed to install Python 3.10"
            fi
        else
            echo "Python 3.10 (+ venv) is already installed."
        fi
    else
        echo "Skipping Python 3.10 install (set SETUP_PYTHON=1 to enable)."
    fi
}

# workspan's Dev Tunnel SSH jobs (workspan run tunnel-host / tunnel-connect) need the sshd
# binary, but run their own key-only sshd on 127.0.0.1:2222 behind the tunnel.
# The system ssh service stays disabled: under WSL mirrored networking a port-22
# listener would be exposed on the Windows host's network. Outside WSL, a service that is
# already on is left alone: on a VM it is the way in.
setup_openssh_server() {
    if ! command -v apt-get >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1 \
        || [[ "$(ps -p 1 -o comm=)" != "systemd" ]]; then
        echo "Skipping openssh-server — needs apt and systemd."
        return 0
    fi

    local -a units=(ssh.service)
    systemctl cat ssh.socket &> /dev/null && units+=(ssh.socket)

    if ! _is_wsl && { systemctl is-enabled --quiet "${units[@]}" 2>/dev/null \
        || systemctl is-active --quiet "${units[@]}" 2>/dev/null; }; then
        echo "The ssh service is on; leaving it."
        return 0
    fi

    if dpkg -s openssh-server &> /dev/null \
        && ! systemctl is-enabled --quiet "${units[@]}" 2>/dev/null \
        && ! systemctl is-active --quiet "${units[@]}" 2>/dev/null; then
        echo "openssh-server is installed and the ssh service is off."
        return 0
    fi

    if ! dpkg -s openssh-server &> /dev/null; then
        echo "Installing openssh-server..."
        if ! sudo apt-get install -y openssh-server; then
            track_failure "apt" "Failed to install: openssh-server"
            return 1
        fi
        # The package enables ssh on install; re-read which units now exist.
        units=(ssh.service)
        systemctl cat ssh.socket &> /dev/null && units+=(ssh.socket)
    fi

    echo "Disabling the system ssh service (${units[*]})..."
    if ! sudo systemctl disable --now "${units[@]}"; then
        track_failure "ssh" "Failed to disable: ${units[*]}"
    fi
}

clean_unneeded_software() {
    echo "Cleaning up unneeded software..."
    sudo apt autoremove -y || track_failure "apt" "Failed to autoremove packages"
}

install_docker() {
    if [[ "${CODESPACES:-}" == "true" || -n "${CODESPACE_NAME:-}" || "$PWD" == /workspaces/* ]]; then
        echo "Skipping Docker install — running inside a Codespace (already provides docker)."
        return 0
    fi

    local docker_present=0
    if command -v docker >/dev/null 2>&1; then
        docker_present=1
        echo "docker CLI already present — skipping package install, ensuring config only."
    fi

    . /etc/os-release

    if (( ! docker_present )); then
        echo "Installing Docker CE for ${ID} ${VERSION_CODENAME}..."

        if ! sudo apt-get install -y -qq ca-certificates curl; then
            track_failure "docker" "Failed to install prerequisites (ca-certificates, curl)"
            return 1
        fi

    if [[ ! -f /etc/apt/keyrings/docker.asc ]]; then
        sudo install -m 0755 -d /etc/apt/keyrings
        if ! sudo curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc; then
            track_failure "docker" "Failed to fetch Docker GPG key"
            return 1
        fi
        sudo chmod a+r /etc/apt/keyrings/docker.asc
    fi

    if [[ ! -f /etc/apt/sources.list.d/docker.list ]]; then
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
            | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
    fi

    if ! sudo apt-get update -qq; then
        track_failure "docker" "Failed to apt-update after adding Docker repo"
        return 1
    fi

    if ! sudo apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
        track_failure "docker" "Failed to install docker-ce + plugins"
        return 1
    fi
    fi  # end: ! docker_present

    if ! getent group docker >/dev/null 2>&1; then
        sudo groupadd docker || track_failure "docker" "Failed to create docker group"
    fi

    if ! id -nG "$USER" | tr ' ' '\n' | grep -q '^docker$'; then
        echo "Adding $USER to the docker group..."
        if ! sudo usermod -aG docker "$USER"; then
            track_failure "docker" "Failed to add $USER to docker group"
        fi
    fi

    if command -v systemctl >/dev/null 2>&1 && [[ "$(ps -p 1 -o comm=)" == "systemd" ]]; then
        if ! sudo systemctl enable --now docker; then
            track_failure "docker" "Failed to enable/start docker service"
        fi
    else
        echo "Note: systemd not detected — start docker manually with: sudo service docker start"
    fi

    echo "Docker installed. Run 'newgrp docker' or open a new shell to use it without sudo."
    sudo docker version --format 'Client: {{.Client.Version}} | Server: {{.Server.Version}}' || true
}

setup_ubuntu() {
    install_neovim
    install_fzf

    if [[ $CODESPACES != "true" ]]; then
        install_nvm
    fi
    install_lazygit
    install_claude_code
    install_copilot_cli
    install_playwright
    setup_python
    # setup_symlinks is NOT called here any more: it is its own step_always in
    # setup.sh, so a failure in this function can no longer cost every symlink.
}

setup_codespace() {
    install_fzf
    install_claude_code
    install_copilot_cli
    setup_python
    # setup_symlinks is NOT called here any more: it is its own step_always in
    # setup.sh, so a failure in this function can no longer cost every symlink.
}
