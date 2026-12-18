#!/bin/zsh

SCRIPT_DIR="${0:A:h}"
echo "Script directory: $SCRIPT_DIR"
source "$SCRIPT_DIR/.bin/setup/common.sh"

# --- flags ---
#   --force          re-run every step
#   --profile <tier> override the profile from the prep marker (core|dev|desktop)
#   --personal       also clone the public personal repos, and remember it: later runs
#                    on this machine act as --personal. The private repos listed in
#                    personal-notes are cloned on every run, with or without it.
#   --no-personal    stop doing that on this machine
#   --windows-admin  (WSL) also run win-dot's elevated run.ps1 — prompts for UAC
#   --windows-keyboard (WSL) also install the Keyflow keyboard layout on Windows
#   --unattended     no sudo (the scheduled update): skip root steps, never prompt
#   reset            clear recorded step state and exit
SETUP_PROFILE_OVERRIDE=""
SETUP_PERSONAL=false
SETUP_WINDOWS_ADMIN=false
SETUP_WINDOWS_KEYBOARD=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)            SETUP_FORCE=true; shift ;;
        --profile)          SETUP_PROFILE_OVERRIDE="$2"; shift 2 ;;
        --profile=*)        SETUP_PROFILE_OVERRIDE="${1#*=}"; shift ;;
        --personal)         SETUP_PERSONAL=true; SETUP_PERSONAL_SET=remember; shift ;;
        --no-personal)      SETUP_PERSONAL=false; SETUP_PERSONAL_SET=forget; shift ;;
        --windows-admin)    SETUP_WINDOWS_ADMIN=true; shift ;;
        --unattended)       SETUP_UNATTENDED=true; shift ;;
        --windows-keyboard) SETUP_WINDOWS_KEYBOARD=true; shift ;;
        reset)              reset_steps; exit 0 ;;
        *)                  shift ;;
    esac
done

# --- Phase 2: the unattended install. Phase 1 (prep) must have run first. ---
READY_MARKER="$HOME/.local/state/dotfiles/ready"
if [[ ! -f "$READY_MARKER" ]]; then
    echo "No prep marker at $READY_MARKER — the interactive Phase 1 hasn't run."
    echo "Run it first:   ./prep.sh"
    echo "(fresh machine: curl -fsSL https://raw.githubusercontent.com/eduuh/dotfiles/main/bootstrap.sh | bash)"
    exit 1
fi
source "$READY_MARKER"   # sets TARGET, PROFILE

# A personal machine stays one. --personal is remembered in its own marker, not in
# READY_MARKER, because prep.sh rewrites that file and would silently forget it. Without
# this, every plain ./setup.sh skipped the personal repos (kube-homelab and the rest).
PERSONAL_MARKER="$HOME/.local/state/dotfiles/personal"
case "${SETUP_PERSONAL_SET:-}" in
    remember) mkdir -p "${PERSONAL_MARKER:h}" && : > "$PERSONAL_MARKER" ;;
    forget)   rm -f "$PERSONAL_MARKER" ;;
    *)        [[ -f "$PERSONAL_MARKER" ]] && SETUP_PERSONAL=true ;;
esac
PROFILE="${SETUP_PROFILE_OVERRIDE:-$PROFILE}"   # --profile wins over the marker
echo "Phase 2 · install   target=${TARGET:-?}  profile=${PROFILE:-?}"

# prep cached sudo; keep it alive WITHOUT prompting. Bail if it has lapsed so the
# long install never blocks on a password. Skipped on codespace / root.
SUDO_PID=""
if [[ "${SETUP_UNATTENDED:-false}" == "true" ]]; then
    # Nobody is there to answer a password or 1Password prompt: any sudo left in a
    # non-root step fails at once and is reported, instead of hanging the run.
    sudo() { command sudo -n "$@"; }
elif [[ "$TARGET" != "codespace" && "${EUID:-$(id -u)}" != "0" ]]; then
    if ! sudo -n true 2>/dev/null; then
        echo "sudo credentials not cached — re-run ./prep.sh, then ./setup.sh."
        exit 1
    fi
    while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
    SUDO_PID=$!
fi

# Project cloning is the slowest part of setup, and
# nothing else depends on it — so never wait on it. Inside tmux the clone opens as a WINDOW
# in the session setup.sh was launched from; outside tmux it detaches with nohup rather than
# conjuring a session to hold it. The runner (setup-projects.sh) records the `projects` step
# on completion, so a later run skips it.
_PROJECTS_LOG="${SETUP_STATE_DIR:-$HOME/.local/state/dotfiles}/projects-clone.log"
_PROJECTS_WINDOW="workspan-clone"

_projects_launch() {
    # Not skipped once done: a repo added to a clone list (dotfiles or personal-notes)
    # must reach machines that already ran setup. Re-running is cheap and detached:
    # existing bare repos are fetched and existing clones pulled, nothing is re-cloned.
    local runner="$SCRIPT_DIR/setup-projects.sh"
    local -a runner_cmd=("$runner")
    [[ "$SETUP_PERSONAL" == "true" ]] && runner_cmd+=(--personal)

    # No tmux, or setup.sh isn't running inside one: detach with nohup so the clone
    # survives setup.sh exiting. A tmux WINDOW needs a session to live in, and the only
    # session we could be sure of was one we created ourselves — so the fallback is a
    # background process and a log, not a session nobody asked for.
    if [[ -z "$TMUX" ]] || ! command -v tmux >/dev/null 2>&1; then
        mkdir -p "$(dirname "$_PROJECTS_LOG")"
        nohup "${runner_cmd[@]}" > "$_PROJECTS_LOG" 2>&1 < /dev/null &
        echo "→ [projects] cloning in background (log: $_PROJECTS_LOG) — setup won't wait."
        return 0
    fi

    local target
    target=$(tmux display-message -p '#S')

    # Don't open a second clone window if one is already running in that session.
    if tmux list-windows -t "$target" -F '#W' 2>/dev/null | grep -qxE "$_PROJECTS_WINDOW|bn-clone"; then
        echo "↻ [projects] clone window '$_PROJECTS_WINDOW' already open in '$target' — leaving it"
        return 0
    fi

    # (@q), not (q): inside double quotes (q) quotes the JOINED array, so
    # `setup-projects.sh --personal` became one word naming a file that does not exist
    # and every --personal clone window died at once. Logged like the nohup path above:
    # the window closes when the clone exits, and without a log that failure was silent.
    mkdir -p "$(dirname "$_PROJECTS_LOG")"
    tmux new-window -d -t "$target" -n "$_PROJECTS_WINDOW" \
        "${(j: :)${(@q)runner_cmd}} 2>&1 | tee ${(q)_PROJECTS_LOG}"
    echo "→ [projects] cloning in tmux window '$_PROJECTS_WINDOW' (session '$target', log: $_PROJECTS_LOG) — setup won't wait."
}

# Platform PACKAGE installation for $1 — ALWAYS run (idempotent) so re-running
# setup reconciles newly added packages without SETUP_FORCE. Tool installs live
# in run_platform_setup below and stay resumable/cached.
install_platform_packages() {
    local distro="$1"
    case "$distro" in
        ubuntu|debian) source "$SCRIPT_DIR/.bin/setup/ubuntu.sh"; update_system; install_common_packages; install_ubuntu_specific_packages; setup_openssh_server ;;
        arch)          source "$SCRIPT_DIR/.bin/setup/arch.sh";   install_yay; install_common_packages_arch; install_arch_specific_packages ;;
        fedora)        source "$SCRIPT_DIR/.bin/setup/fedora.sh"; install_fedora_packages ;;
        codespace)     source "$SCRIPT_DIR/.bin/setup/ubuntu.sh"; update_system; install_common_packages ;;
        darwin)        source "$SCRIPT_DIR/.bin/setup/mac.sh";    install_homebrew; install_brew_bundle ;;
        termux)        source "$SCRIPT_DIR/.bin/setup/termux.sh"; update_system; install_common_packages; install_termux_specific_packages ;;
        *) return 2 ;;
    esac
}

# OS-specific TOOL/config setup for $1 (one resumable step). Packages are handled
# separately by install_platform_packages (always-run) before this.
run_platform_setup() {
    local distro="$1"
    case "$distro" in
        ubuntu|debian) source "$SCRIPT_DIR/.bin/setup/ubuntu.sh"; setup_ubuntu ;;
        arch)          source "$SCRIPT_DIR/.bin/setup/arch.sh";   setup_arch ;;
        fedora)        source "$SCRIPT_DIR/.bin/setup/fedora.sh"; setup_fedora ;;
        codespace)     source "$SCRIPT_DIR/.bin/setup/ubuntu.sh"; setup_codespace ;;
        darwin)
            source "$SCRIPT_DIR/.bin/setup/mac.sh"
            setup_kanata_service
            setup_mac
            ;;
        termux)        source "$SCRIPT_DIR/.bin/setup/termux.sh"; setup_termux ;;
        *) return 2 ;;
    esac
}

main() {
    local distro=$(detect_distro)

    case "$distro" in
        ubuntu|debian|arch|fedora|codespace|darwin|termux) ;;
        *) track_failure "distro" "Unsupported distribution: $distro"; print_failure_summary; exit 1 ;;
    esac

    # step <name> <min-profile> <targets> <cmd…> — profile/target filtered,
    # then idempotent + resumable. Records on success; failed steps resume.
    step rust               core wsl,linux,mac,termux install_rust
    step_always sccache     core wsl,linux,mac install_sccache
    step_always mold        core wsl,linux     install_mold
    # Its own step, not part of platform-<distro>: that step is recorded, so a tool added
    # inside it never reaches a machine that already ran setup. macOS gets yq from the Brewfile.
    step_always yq          core wsl,linux,codespace install_yq
    # Before the workspan step, deliberately: workspan creates ~/projects/branch-notes (its
    # state dir) the moment it first runs, and a directory that already exists is not a clone. step_always
    # because a machine that ran setup before this step existed must still pick it up.
    step_always branch-notes core all  ensure_branch_notes
    step workspan           core all   setup_workspan
    # Re-runs keep the machine current: upgrade the system's own packages first, so the
    # packages step below never installs against a stale package database.
    step_always system-upgrade core all upgrade_system_packages "$distro"
    step_always "packages-$distro" core all install_platform_packages "$distro"

    # Stow is its own step, and it runs BEFORE platform setup. It used to be the last
    # line of every setup_<distro>, so anything failing earlier in that step — a
    # neovim/fzf/nvm/lazygit/playwright install, a python venv — took every $HOME
    # symlink down with it, silently: the machine came up with no .zshrc, no .gitconfig
    # and no .bin, and the only trace was a missing "platform-<distro>" done-marker.
    #
    # step_always for the same reason as packages: adding a file to the repo must be
    # picked up by a re-run, and a recorded marker would skip the stow forever. Stow
    # is idempotent and cheap, so re-running costs nothing. Needs `stow` itself, which
    # the packages step above installs.
    step_always symlinks    core all   setup_symlinks
    step_always terminal-picker core all setup_terminal_picker
    # Fewer 1Password prompts: reuse ssh connections, and share the sudo timestamp across ttys.
    step_always ssh-multiplex  core all            setup_ssh_multiplex
    step_always sudo-timestamp core wsl,linux,mac  setup_sudo_timestamp

    step "platform-$distro" core all   run_platform_setup "$distro"
    # platform-<distro> is recorded, so its installs never run again. This brings what it
    # (and the steps below) installed up to the versions.lock pins, or to the latest release
    # for unpinned tools, on every run.
    step_always tool-updates core all update_installed_tools

    if [[ "$distro" == "arch" || "$distro" == "darwin" ]]; then
        step_always blender-mcp desktop linux,mac bash "$SCRIPT_DIR/.bin/setup/blender.sh"
    fi

    # Builds only; the layout lives in the keyflow repo and the root service install is
    # a manual step (see setup_keyflow_linux).
    step_always keyflow desktop linux setup_keyflow_linux

    # Editor setup cannot depend on the detached, cached project-clone step.
    step_always nvim-config core all setup_nvim

    # personal-notes always, and synchronously: the detached project clone below is
    # skipped once its marker is recorded, and the personal repo setup script it
    # runs lives inside personal-notes — so this must land first, on every run.
    step_always personal-notes core all ensure_personal_notes

    # tmux comes from the platform packages above (workspan's install.sh, in the workspan step, builds a
    # newer one when the distro's is below its floor); fire the clone into a detached session
    # now so it runs alongside the remaining tool steps and keeps going after setup exits.
    _projects_launch

    # The Windows half of a WSL machine: win-dot's own PowerShell installers, run
    # against the clone that clone_repos routed onto the Windows filesystem.
    #
    # AFTER _projects_launch, which is what creates that clone — but that launch is
    # detached, so on a genuinely fresh machine the clone may not exist yet and this
    # step says so and skips rather than failing. The next setup run installs it.
    # step_always for the same reason: a recorded marker from that first, clone-less
    # run would skip the Windows install forever.
    step_always windows-side core wsl setup_windows_side

    # Opt-in, and last among the Windows steps: it raises a UAC dialog and asks its
    # own question, so it must never sit in the middle of an unattended run.
    if [[ "$SETUP_WINDOWS_ADMIN" == "true" ]]; then
        step_always windows-admin core wsl setup_windows_admin
    fi

    if [ "$distro" != "termux" ]; then
        step tmux-plugins core all   install_tmux_plugins
        step zoxide       core all   install_zoxide
        step starship     core all   install_starship
        step pnpm         dev  all   install_pnpm
        step_always dotnet11 dev wsl,linux,mac,codespace install_dotnet11
        step talosctl     dev  all   install_talosctl
        step git-hooks    core all   setup_git_hooks
        step shell-zsh    core all   change_shell_to_zsh
    fi

    # Clean up sudo keepalive
    [[ -n "$SUDO_PID" ]] && kill "$SUDO_PID" 2>/dev/null

    if [[ "${FEDORA_REBOOT_NEEDED:-0}" == "1" ]]; then
        echo "⚠ Fedora atomic: some packages were layered into the next deployment."
        echo "  Reboot to finalize them:  systemctl reboot"
    fi

    print_failure_summary
}

main
