#!/bin/zsh

# Pinned tool versions (repo-root versions.lock). ${(%):-%x} resolves this file's
# path even when sourced, so the lock loads regardless of who sources common.sh.
_COMMON_DIR="${${(%):-%x}:A:h}"
[[ -f "$_COMMON_DIR/../../versions.lock" ]] && source "$_COMMON_DIR/../../versions.lock"

# Optional external env vars, defaulted so common.sh is safe under `set -u`. prep.sh sources
# this with `set -u`; an unset reference there aborts the whole source, which would drop
# every function defined below the first such reference (e.g. detect_distro / _is_wsl).
: "${CODESPACES:=}"
: "${TERMUX_VERSION:=}"
: "${WINDOWS_PROJECTS_DIR:=}"
: "${SETUP_FAILURES_FILE:=}"
: "${SETUP_PERSONAL:=false}"

# Failure tracking - collect errors instead of exiting
typeset -ga SETUP_FAILURES=()

track_failure() {
    local component="$1"
    local message="$2"
    SETUP_FAILURES+=("[$component] $message")
    # A background job gets its own COPY of the array, so failures inside the
    # parallel clones never reached the parent and setup happily reported
    # "no failures". When a collector file is set, append there too; whoever set
    # it drains the file back into the array after `wait`. Short O_APPEND writes
    # from concurrent jobs don't interleave.
    if [[ -n "${SETUP_FAILURES_FILE:-}" ]]; then
        print -r -- "[$component] $message" >> "$SETUP_FAILURES_FILE"
    fi
    echo "WARNING: $message (continuing...)"
}

# Drain a collector file written by background jobs into SETUP_FAILURES.
_drain_failures() {
    local file="$1" line
    [[ -s "$file" ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] && SETUP_FAILURES+=("$line")
    done < "$file"
}

# Run a command and track failure if it fails
run_or_track() {
    local component="$1"
    shift
    if ! "$@"; then
        track_failure "$component" "Failed: $*"
        return 1
    fi
    return 0
}

# --- Resumable step runner -------------------------------------------------
# Records completed steps so a re-run skips them and a failed run resumes where
# it stopped. State lives alongside the prep "ready" marker.
SETUP_STATE_DIR="${SETUP_STATE_DIR:-$HOME/.local/state/dotfiles}"
SETUP_DONE_FILE="${SETUP_DONE_FILE:-$SETUP_STATE_DIR/done}"
SETUP_FORCE="${SETUP_FORCE:-false}"

_step_is_done() {
    [[ -f "$SETUP_DONE_FILE" ]] && grep -qxF "$1" "$SETUP_DONE_FILE"
}

_step_mark_done() {
    mkdir -p "$SETUP_STATE_DIR"
    grep -qxF "$1" "$SETUP_DONE_FILE" 2>/dev/null || print -r -- "$1" >> "$SETUP_DONE_FILE"
}

# run_step <name> <command> [args...]
# Runs the command once; skips if already recorded (unless SETUP_FORCE=true).
# Records on SUCCESS only, so a failed step is retried on the next run.
run_step() {
    local name="$1"; shift
    if [[ "$SETUP_FORCE" != "true" ]] && _step_is_done "$name"; then
        echo "✓ [$name] already done — skipping"
        return 0
    fi
    echo "▶ [$name] ..."
    if "$@"; then
        _step_mark_done "$name"
        return 0
    fi
    track_failure "$name" "step '$name' failed"
    return 1
}

# Forget recorded steps so the next run re-does everything.
reset_steps() {
    rm -f "$SETUP_DONE_FILE"
    echo "Cleared step state ($SETUP_DONE_FILE)."
}

# --- Profiles & targets ----------------------------------------------------
# Nested tiers: core ⊂ dev ⊂ desktop. The active PROFILE includes its own tier
# and every tier below it. TARGET is one of codespace|wsl|linux|mac|termux.
# Both come from the prep "ready" marker.
_profile_rank() {
    case "$1" in core) echo 1;; dev) echo 2;; desktop) echo 3;; *) echo 0;; esac
}

# True if the active PROFILE includes tier $1.
_profile_includes() {
    [[ $(_profile_rank "${PROFILE:-desktop}") -ge $(_profile_rank "$1") ]]
}

# True if the active TARGET is in $1 ("all" or a comma list like "linux,mac").
_target_matches() {
    [[ "$1" == "all" ]] && return 0
    local t
    for t in ${(s:,:)1}; do
        [[ "$t" == "${TARGET:-}" ]] && return 0
    done
    return 1
}

# Steps that need root. An --unattended run (the scheduled update) has no one to answer
# sudo, so it skips these; an interactive ./setup.sh still runs them.
SETUP_ROOT_STEPS=(system-upgrade 'packages-*' 'platform-*' sudo-timestamp shell-zsh windows-admin)

_skip_unattended() {
    [[ "${SETUP_UNATTENDED:-false}" == "true" ]] || return 1
    local pat
    for pat in $SETUP_ROOT_STEPS; do
        if [[ "$1" == ${~pat} ]]; then
            echo "· [$1] skipped (unattended: needs root)"
            return 0
        fi
    done
    return 1
}

# step <name> <min_profile> <targets> <command> [args...]
#   min_profile: core|dev|desktop — run only if the active PROFILE includes it
#   targets:     "all" or csv (e.g. "linux,mac") — run only if TARGET matches
# Passes through to run_step (so it's still idempotent + resumable).
step() {
    local name="$1" min_profile="$2" targets="$3"; shift 3
    if ! _profile_includes "$min_profile"; then
        echo "· [$name] skipped (profile ${PROFILE:-?} < $min_profile)"
        return 0
    fi
    if ! _target_matches "$targets"; then
        echo "· [$name] skipped (target ${TARGET:-?} not in $targets)"
        return 0
    fi
    _skip_unattended "$name" && return 0
    run_step "$name" "$@"
}

# step_always <name> <min_profile> <targets> <cmd> [args...]
# Like step(), but ALWAYS runs — never recorded in the done-file. Use for work
# that must reconcile on every run (e.g. package installs, so re-running setup
# picks up newly added packages without needing SETUP_FORCE). The command MUST
# be idempotent. Failures are tracked but don't abort the run.
step_always() {
    local name="$1" min_profile="$2" targets="$3"; shift 3
    if ! _profile_includes "$min_profile"; then
        echo "· [$name] skipped (profile ${PROFILE:-?} < $min_profile)"
        return 0
    fi
    if ! _target_matches "$targets"; then
        echo "· [$name] skipped (target ${TARGET:-?} not in $targets)"
        return 0
    fi
    _skip_unattended "$name" && return 0
    echo "▶ [$name] (always) ..."
    if "$@"; then
        return 0
    fi
    track_failure "$name" "step '$name' failed"
    return 1
}

# Install a package with error tracking (generic wrapper)
install_package() {
    local pkg="$1"
    local install_cmd="$2"

    echo "Installing $pkg..."
    if ! eval "$install_cmd" 2>&1; then
        track_failure "package" "Failed to install $pkg"
        return 1
    fi
    return 0
}

# --- App / setup-repo installers -------------------------------------------
# Some setup repos ship their own install.sh that provisions their tools + config
# (workspan does). Those installers drop binaries + symlinks into a bin dir; point them
# at an UNMANAGED dir that's already on PATH so they never overwrite stow-tracked
# files in ~/.bin (itself a symlink into this repo). ~/.local/bin is first on PATH
# (.zshenv/.zshrc).
APP_BIN_DIR="${APP_BIN_DIR:-$HOME/.local/bin}"

# run_app_installer <installer> [args...] — run an app's own install.sh with its
# binaries directed at $APP_BIN_DIR. The app-specific target env (e.g. BN_BIN_DIR)
# is the caller's job; this guarantees the dir exists and runs the script.
run_app_installer() {
    local installer="$1"; shift
    [[ -f "$installer" ]] || { echo "run_app_installer: not found: $installer" >&2; return 1; }
    mkdir -p "$APP_BIN_DIR"
    bash "$installer" "$@"
}

# setup_repo <git-url> [install-args...] — bootstrap an external "setup repo" that
# owns its own install.sh. Instead of vendoring such a repo as a submodule, we clone
# it into the standard worktree layout (~/projects/worktree/<name>/main, the same one
# clone_repos keeps updated) and run its installer. Add a new one by calling this from
# a step in setup.sh. Idempotent: re-clones only when the worktree is missing, and the
# installer itself is expected to be re-runnable.
setup_repo() {
    local url="$1"; shift
    local name="${${url##*/}%.git}"
    if _is_private_eduuh_repo "$url"; then
        _use_gh_personal_credentials || return 1
    fi
    url=$(_resolve_repo_remote "$url")
    local wt_main="$HOME/projects/worktree/$name/main"

    if [[ ! -d "$wt_main" ]]; then
        echo "[$name] cloning setup repo ($url)…"
        if ! "$_COMMON_DIR/../wt" clone "$url"; then
            track_failure "$name" "setup-repo clone failed: $url"; return 1
        fi
    fi
    if [[ ! -f "$wt_main/install.sh" ]]; then
        track_failure "$name" "no install.sh in $wt_main"; return 1
    fi

    # A private repo's installer fetches its OWN prebuilt release with `gh` (workspan does),
    # which would otherwise use the machine's ACTIVE account — the work one — 404, and
    # silently fall back to a from-source build. Scoped to this call so other `gh`
    # usage keeps the active account.
    if _is_private_eduuh_repo "$url"; then
        local -x GH_TOKEN="$(gh auth token -u "$GH_PERSONAL_ACCOUNT" 2>/dev/null)"
    fi

    echo "[$name] running install.sh $*…"
    if run_app_installer "$wt_main/install.sh" "$@"; then
        return 0
    fi

    # Opt-in source-build fallback: SETUP_REPO_BUILD_FALLBACK names a script in the repo
    # (workspan: build.sh) that compiles the checkout and installs the result. Used when
    # install.sh's prebuilt download is unavailable — no release published yet, a failed
    # release run, or a platform the release skips.
    local fallback="${SETUP_REPO_BUILD_FALLBACK:-}"
    if [[ -n "$fallback" && -f "$wt_main/$fallback" ]]; then
        echo "[$name] install.sh failed — falling back to building from source ($fallback $*)…"
        if run_app_installer "$wt_main/$fallback" "$@"; then
            return 0
        fi
        track_failure "$name" "install.sh and the $fallback source-build fallback both failed"; return 1
    fi
    track_failure "$name" "install.sh failed"; return 1
}

# Print all failures at the end
print_failure_summary() {
    if [[ ${#SETUP_FAILURES[@]} -eq 0 ]]; then
        echo ""
        echo "=========================================="
        echo "  Setup completed with no failures!"
        echo "=========================================="
        return 0
    fi

    echo ""
    echo "=========================================="
    echo "  Setup completed with ${#SETUP_FAILURES[@]} failure(s):"
    echo "=========================================="
    for failure in "${SETUP_FAILURES[@]}"; do
        echo "  - $failure"
    done
    echo "=========================================="
    echo ""
    echo "You may need to manually fix these issues."
    return 1
}

# Define common software based on environment
# Note: zoxide is NOT in Ubuntu apt repos, so it's installed separately via install_zoxide
if [ "$CODESPACES" = "true" ]; then
    common_software=(
        git stow ripgrep tmux zsh unzip tree jq
    )
else
    common_software=(
        git stow make cmake ripgrep tmux zsh unzip tree jq
    )
fi

detect_distro() {
    if [ "$CODESPACES" = "true" ]; then
        echo "codespace"
    elif [ -n "$TERMUX_VERSION" ] || [ -d "/data/data/com.termux" ]; then
        echo "termux"
    elif [ -f /etc/os-release ]; then
        . /etc/os-release
        # Derivatives (Omarchy, EndeavourOS, Pop!_OS, …) report their own ID but
        # name their base in ID_LIKE — fold them onto the base we have setup for.
        case "$ID" in
            ubuntu|debian|arch|fedora) echo "$ID"; return ;;
        esac
        local base
        for base in ${=ID_LIKE:-}; do
            case "$base" in
                ubuntu|debian|arch|fedora) echo "$base"; return ;;
            esac
        done
        echo "$ID"
    elif [ "$(uname)" = "Darwin" ]; then
        echo "darwin"
    else
        echo "Unknown"
    fi
}

# Windows-side setup (WSL only). Sourced unconditionally — every function in it
# guards on _is_wsl, so it costs nothing on Linux/mac and keeps the source list
# from needing a platform test of its own.
[[ -f "$_COMMON_DIR/windows.sh" ]] && source "$_COMMON_DIR/windows.sh"

# Repos that get regular (non-bare) clones at ~/projects/reponame.
# Single source of truth, shared with .bin/wt (see regular-repos.zsh).
if [[ -f "$_COMMON_DIR/regular-repos.zsh" ]]; then
    source "$_COMMON_DIR/regular-repos.zsh"
else
    REGULAR_CLONE_REPOS=(personal-notes eduuh notes)  # nvim, dotfiles, workspan are bare+worktree (see regular-repos.zsh)
fi

# Repos that should live on the Windows filesystem when on WSL
# (cloned to $WINDOWS_PROJECTS_DIR/<name>, symlinked at ~/projects/<name>).
# win-dot and keyflow are Windows applications — they are built and run from the
# Windows side, so a clone inside the WSL filesystem would be unusable there.
WINDOWS_CLONE_REPOS=(personal-notes notes win-dot keyflow)

# The GitHub account that owns every private repo below. `gh auth status` alone is
# NOT a sufficient check for it: a work machine IS logged in — as the work account —
# so that check passes and the clone then dies with a bare "Repository not found".
# That is what left a machine with no personal-notes and no atlas while the
# summary blamed the clone rather than the identity.
GH_PERSONAL_ACCOUNT="${GH_PERSONAL_ACCOUNT:-eduuh}"

# Private repos under $GH_PERSONAL_ACCOUNT. An SSH clone of these uses whatever key
# the machine has, and on a work machine that key belongs to the work account, which
# cannot see them. So they are routed over HTTPS with a gh credential helper pinned
# to $GH_PERSONAL_ACCOUNT — the trick PERSONAL_NOTES_REMOTE already used, now shared
# by every private repo instead of that one.
#
# Names only; the owner is always $GH_PERSONAL_ACCOUNT and is matched separately.
# `notes` is deliberately absent: nothing here clones eduuh/notes.
PRIVATE_EDUUH_REPOS=(personal-notes atlas branch-notes)

# Match on OWNER/NAME so another owner's repo never receives the personal token.
_is_private_eduuh_repo() {
    local url="$1" path
    case "$url" in
        git@github.com:*)     path="${url#git@github.com:}" ;;
        https://github.com/*) path="${url#https://github.com/}" ;;
        *)                    return 1 ;;   # file:// (tests) and other hosts
    esac
    path="${path%.git}"
    [[ "$path" == "$GH_PERSONAL_ACCOUNT/"* ]] || return 1
    local name="${path#*/}"
    for r in "${PRIVATE_EDUUH_REPOS[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

# Rewrite git@github.com:<owner>/<repo>.git → https://github.com/<owner>/<repo>.git
# for the private repos above, so they pick up the credential helper. Every other URL
# passes through untouched.
_resolve_repo_remote() {
    local url="$1"
    if _is_private_eduuh_repo "$url" && [[ "$url" == git@github.com:* ]]; then
        echo "https://github.com/${url#git@github.com:}"
    else
        echo "$url"
    fi
}

# Export a git credential helper that hands out $GH_PERSONAL_ACCOUNT's token for
# github.com over HTTPS. Pinned with `gh auth token -u`, so it works when gh holds
# several accounts and the ACTIVE one is the work account — and without switching the
# active account out from under the user's other gh usage.
#
# Exported (not `local -x`) so background `_clone_single_repo` jobs, and the `wt`
# clones they shell out to, inherit it. Probed once per process and the verdict
# cached: every private-repo entry point calls this, and without the cache a machine
# missing the account would stack one identical failure per repo.
_GH_PERSONAL_CREDS_STATE=""
_use_gh_personal_credentials() {
    case "$_GH_PERSONAL_CREDS_STATE" in
        ok)   return 0 ;;
        fail) return 1 ;;
    esac
    if ! command -v gh >/dev/null 2>&1; then
        _GH_PERSONAL_CREDS_STATE=fail
        track_failure "gh-auth" "gh not installed — cannot clone private $GH_PERSONAL_ACCOUNT repos (${PRIVATE_EDUUH_REPOS[*]})"
        return 1
    fi
    if ! gh auth token -u "$GH_PERSONAL_ACCOUNT" >/dev/null 2>&1; then
        _GH_PERSONAL_CREDS_STATE=fail
        local active
        active=$(gh api user --jq .login 2>/dev/null)
        track_failure "gh-auth" "gh has no '$GH_PERSONAL_ACCOUNT' account (active: ${active:-none}) — run 'gh auth login' as $GH_PERSONAL_ACCOUNT, then re-run setup. Until then these stay missing: ${PRIVATE_EDUUH_REPOS[*]}"
        return 1
    fi
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="credential.https://github.com.helper"
    export GIT_CONFIG_VALUE_0="!f() { echo username=$GH_PERSONAL_ACCOUNT; echo password=\$(gh auth token -u $GH_PERSONAL_ACCOUNT); }; f"
    export GIT_TERMINAL_PROMPT=0
    _GH_PERSONAL_CREDS_STATE=ok
}

_is_regular_repo() {
    local name="$1"
    for r in "${REGULAR_CLONE_REPOS[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

_is_wsl() {
    grep -qi microsoft /proc/version 2>/dev/null
}

# Resolve the current Windows user's profile as a WSL path (e.g. /mnt/c/Users/<user>).
# Computed lazily and cached so non-WSL hosts never pay the cmd.exe round-trip and
# WSL hosts pay it once, however many callers ask.
_windows_user_profile() {
    if [ -z "$WINDOWS_USER_PROFILE" ]; then
        _is_wsl || return 1
        local userprofile
        userprofile=$(/mnt/c/Windows/System32/cmd.exe /c "echo %USERPROFILE%" 2>/dev/null | tr -d '\r\n')
        [ -z "$userprofile" ] && return 1
        WINDOWS_USER_PROFILE="$(wslpath "$userprofile" 2>/dev/null)"
        [ -z "$WINDOWS_USER_PROFILE" ] && return 1
    fi
    echo "$WINDOWS_USER_PROFILE"
}

# Resolve the Windows-side `projects` directory under the current Windows user's
# profile (e.g. /mnt/c/Users/<user>/projects).
_windows_projects_dir() {
    if [ -z "$WINDOWS_PROJECTS_DIR" ]; then
        local profile
        profile=$(_windows_user_profile) || return 1
        WINDOWS_PROJECTS_DIR="$profile/projects"
    fi
    echo "$WINDOWS_PROJECTS_DIR"
}

_is_windows_repo() {
    local name="$1"
    _is_wsl || return 1
    for r in "${WINDOWS_CLONE_REPOS[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

# Resolve the on-disk path a regular clone should live at, honoring WSL→Windows rules
_regular_clone_target() {
    local name="$1"
    if _is_windows_repo "$name"; then
        echo "$(_windows_projects_dir)/$name"
    else
        echo "$HOME/projects/$name"
    fi
}

# Repos to clone SHALLOW, as name -> depth. A multi-GB monorepo whose deep history
# nobody reads costs hours of transfer and tens of GB on disk; a bounded depth gets
# a usable checkout in minutes. Empty here — the private repo lists append to it, the
# same way they append to REGULAR_CLONE_REPOS / WINDOWS_CLONE_REPOS, so no work repo
# name lands in public dotfiles.
typeset -gA SHALLOW_CLONE_DEPTH

# Repos to clone PARTIAL, as name -> filter (e.g. blob:none). A blobless clone fetches every
# commit and tree but no file contents; git downloads a file's contents the first time something
# needs them (a checkout, a diff). For a huge monorepo that turns an hours-long first clone of the
# whole history into minutes, and later fetches stay small. Empty here; the private repo lists
# append to it, like SHALLOW_CLONE_DEPTH, so no work repo name lands in public dotfiles.
typeset -gA PARTIAL_CLONE_FILTER

# Bare repos whose remote.origin.fetch should not be every branch, as name -> refspec
# (e.g. '+refs/heads/main:refs/remotes/origin/main'). A repo with tens of thousands of branches
# spends minutes negotiating all of them on every fetch; fetch other branches on demand instead.
# Empty here; set from the private repo lists. Default (unset): all branches.
typeset -gA FETCH_REFSPEC

# Clone flag for $1's partial-clone filter, empty for a full clone.
_clone_filter_args() {
    local filter="${PARTIAL_CLONE_FILTER[$1]:-}"
    [[ -z "$filter" ]] && return 0
    echo "--filter=$filter"
}

# Clone flags for $1, empty for a normal full clone.
#
# --depth implies --single-branch, and that is LEFT IN PLACE deliberately. Adding
# --no-single-branch looks like the friendlier choice — a shallow clone that can
# still see every branch — but it asks the server to compute a depth-limited
# boundary for every ref, and these are exactly the repos where that is ruinous:
# Sydney has ~49,700 branches, and the clone hung with the pack still empty and no
# bytes moving. Single-branch finished instead.
#
# The cost is that other branches are not fetched up front. Getting one afterwards
# is a normal fetch:
#     git fetch --depth 1000 origin <branch> && git checkout <branch>
_clone_depth_args() {
    local name="$1" depth="${SHALLOW_CLONE_DEPTH[$1]:-}"
    [[ -z "$depth" ]] && return 0
    echo "--depth $depth --shallow-submodules"
}

# Git settings a clone on the Windows filesystem needs. Applied on every run, not
# only at clone time: the settings are what keep the clone *updatable*, and a clone
# made before they existed would otherwise stay broken forever.
#
#   core.filemode false — NTFS has no exec bit, so every file reads as "mode changed".
#   core.autocrlf true  — Windows tooling (and Windows git, which defaults to true)
#     rewrites the checkout with CRLF. Without this git calls every tracked file
#     modified, and clone_repos' "Skipping: unsaved changes." guard then refuses to
#     pull the repo ever again — which is how the win-dot clone sat 4 commits behind
#     with a 28-file diff nobody had written.
_apply_windows_clone_config() {
    local dir="$1"
    git -C "$dir" config core.filemode false
    git -C "$dir" config core.autocrlf true
}

# Conventional dependency installers, tried in order after a clone/update.
# These must be idempotent and non-interactive: project clones run in background.
_REPO_INSTALL_SCRIPTS=(install.sh install-deps.sh)

_run_repo_install_script() {
    local repo_path="$1" repo_name="$2" script
    if [[ "$repo_name" == "nvim" ]]; then
        # Its shell installer only supports apt/Homebrew; bootstrap.lua is portable.
        setup_nvim
        return $?
    fi
    for script in "${_REPO_INSTALL_SCRIPTS[@]}"; do
        [ -f "$repo_path/$script" ] || continue
        echo "[$repo_name] Running $script..."
        if [ -x "$repo_path/$script" ]; then
            ( cd "$repo_path" && "./$script" ) || track_failure "$repo_name" "$script failed"
        else
            # Tracked without the exec bit (common on the Windows filesystem, where
            # core.filemode is false) — still runnable.
            ( cd "$repo_path" && sh "./$script" ) || track_failure "$repo_name" "$script failed"
        fi
        return 0   # first match wins; a repo has one installer
    done
    return 0
}

# ~/projects/<name> exists as a real directory that is NOT a repo — adopt it into a
# fresh clone instead of giving up on it.
#
# This is not hypothetical: workspan CREATES ~/projects/branch-notes (jobs/, a per-host
# state dir) the first time it runs, and its install.sh runs it, so on a
# fresh machine that directory is always there before the clone reaches it. The old
# behaviour — track_failure "exists but is not a git repo" — left the notes store
# permanently un-synced: workspan happily wrote into a plain local directory that had no
# remote and no history.
#
# Clone alongside, move the pre-existing local files in, and swap. The repo version
# wins on a collision and the local copy is kept as <name>.local-<stamp>, matching
# how _stow_with_backup resolves the same kind of conflict.
_adopt_dir_into_clone() {
    local repo="$1" dir="$2" name="$3"
    local tmp="${dir}.adopt-$$"
    local -a depth_args
    depth_args=(${=$(_clone_depth_args "$name")})

    echo "[$name] $dir exists but is not a git repo — adopting it into a fresh clone..."
    if ! git clone --recurse-submodules "${depth_args[@]}" "$repo" "$tmp"; then
        rm -rf "$tmp"
        track_failure "$name" "Failed to clone $repo while adopting $dir"
        return 1
    fi

    local stamp f base
    stamp=$(date +%Y%m%d%H%M%S)
    for f in "$dir"/*(ND) "$dir"/.*(ND); do
        base="${f:t}"
        [[ "$base" == "." || "$base" == ".." ]] && continue
        if [[ -e "$tmp/$base" ]]; then
            mv "$f" "$tmp/$base.local-$stamp" &&
                echo "[$name]   $base also exists in the repo — local copy kept as $base.local-$stamp"
        else
            mv "$f" "$tmp/$base" && echo "[$name]   adopted $base"
        fi
    done

    if ! rmdir "$dir" 2>/dev/null; then
        rm -rf "$tmp"
        track_failure "$name" "$dir still not empty after adopting — left untouched"
        return 1
    fi
    mv "$tmp" "$dir" || { track_failure "$name" "Failed to move $tmp into place at $dir"; return 1; }
    echo "[$name] adopted $dir into a clone of $repo"
}

_clone_single_repo() {
    local REPO="$1"
    local REPO_NAME=$(basename "$REPO" .git)

    # Private repos go over gh-authenticated HTTPS, never the machine's SSH key.
    # Checked per repo rather than once up front because this is also reached from
    # the work/personal hooks and from setup-projects.sh, which have no shared entry.
    if _is_private_eduuh_repo "$REPO"; then
        _use_gh_personal_credentials || return 1
    fi
    REPO=$(_resolve_repo_remote "$REPO")

    if _is_regular_repo "$REPO_NAME"; then
        local CLONE_DIR
        CLONE_DIR=$(_regular_clone_target "$REPO_NAME")
        local SYMLINK_DIR=~/projects/"$REPO_NAME"

        if [ -d "$CLONE_DIR" ] && [ ! -L "$CLONE_DIR" ]; then
            if [ -d "$CLONE_DIR/.git" ]; then
                cd "$CLONE_DIR"
                # Before the dirty check, not after: these settings are what decide
                # whether the working tree *looks* dirty in the first place.
                _is_windows_repo "$REPO_NAME" && _apply_windows_clone_config "$CLONE_DIR"
                if ! git diff --quiet || ! git diff --cached --quiet; then
                    echo "[$REPO_NAME] Skipping: unsaved changes."
                else
                    echo "[$REPO_NAME] Updating..."
                    git pull origin "$(git symbolic-ref --short HEAD)" || echo "[$REPO_NAME] Failed to pull."
                    git submodule update --init --recursive || echo "[$REPO_NAME] Failed to update submodules."
                fi
                cd ~
            else
                _adopt_dir_into_clone "$REPO" "$CLONE_DIR" "$REPO_NAME" || return 1
            fi
        else
            if _is_windows_repo "$REPO_NAME"; then
                local win_dir
                win_dir=$(_windows_projects_dir) || { echo "[$REPO_NAME] Could not resolve Windows projects dir."; return 1; }
                mkdir -p "$win_dir" || { echo "[$REPO_NAME] Failed to create $win_dir."; return 1; }
            fi
            local -a depth_args
            depth_args=(${=$(_clone_depth_args "$REPO_NAME")})
            depth_args+=(${=$(_clone_filter_args "$REPO_NAME")})
            if (( ${#depth_args} )); then
                echo "[$REPO_NAME] Cloning (regular, shallow ${depth_args[2]}) → $CLONE_DIR..."
            else
                echo "[$REPO_NAME] Cloning (regular) → $CLONE_DIR..."
            fi
            if ! git clone --recurse-submodules "${depth_args[@]}" "$REPO" "$CLONE_DIR"; then
                track_failure "$REPO_NAME" "Failed to clone $REPO into $CLONE_DIR"
                return 1
            fi
            if _is_windows_repo "$REPO_NAME"; then
                _apply_windows_clone_config "$CLONE_DIR"
            fi
        fi

        # Symlink ~/projects/<name> → $CLONE_DIR if cloned to a non-default location
        if [ "$CLONE_DIR" != "$SYMLINK_DIR" ] && [ ! -e "$SYMLINK_DIR" ]; then
            ln -s "$CLONE_DIR" "$SYMLINK_DIR" && echo "[$REPO_NAME] Symlinked $SYMLINK_DIR → $CLONE_DIR"
        fi
        _run_repo_install_script "$CLONE_DIR" "$REPO_NAME"
    else
        local BARE_PATH=~/projects/bare/"${REPO_NAME}.git"
        local WT_BASE=~/projects/worktree/"$REPO_NAME"
        local ACTIVE_WORKTREE=""

        if [ -d "$BARE_PATH" ]; then
            echo "[$REPO_NAME] Updating (bare)..."
            cd "$BARE_PATH" || return 1
            git fetch origin
            local DEFAULT_BRANCH=$(git symbolic-ref --short HEAD)
            local CURRENT_WORKTREE="$WT_BASE/$DEFAULT_BRANCH"

            if [ -d "$CURRENT_WORKTREE" ]; then
                cd "$CURRENT_WORKTREE"
                git pull origin "$DEFAULT_BRANCH" || echo "[$REPO_NAME] Failed to pull."
                ACTIVE_WORKTREE="$CURRENT_WORKTREE"
            fi
            cd ~
        else
            # Fresh bare clone — delegate to the worktree manager so there's one
            # implementation of "bare clone + default-branch worktree". wt uses
            # the same regular-repos.zsh classification, so it agrees this is bare.
            echo "[$REPO_NAME] Cloning (bare) via wt..."
            WT_CLONE_FILTER="${PARTIAL_CLONE_FILTER[$REPO_NAME]:-}" \
            WT_FETCH_REFSPEC="${FETCH_REFSPEC[$REPO_NAME]:-}" \
                "$_COMMON_DIR/../wt" clone "$REPO" || track_failure "$REPO_NAME" "wt clone failed for $REPO"
            # wt clone always checks out the default branch into its own dir under
            # $WT_BASE; there's exactly one at this point, so just glob for it.
            ACTIVE_WORKTREE=$(find "$WT_BASE" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -n1)
        fi

        if [ -n "$ACTIVE_WORKTREE" ]; then
            _run_repo_install_script "$ACTIVE_WORKTREE" "$REPO_NAME"
        fi
    fi
}

_setup_nvim_config() {
    local wt_main="$HOME/projects/worktree/nvim/main"
    local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
    local config_path="$config_home/nvim"
    if [ ! -d "$wt_main" ]; then
        echo "[nvim] main worktree not found at $wt_main." >&2
        return 1
    fi
    [[ -L "$config_path" && "$config_path" -ef "$wt_main" ]] && return 0
    mkdir -p "$config_home" || return 1
    if [[ -e "$config_path" || -L "$config_path" ]]; then
        local backup="${config_path}.backup-$(date +%Y%m%d-%H%M%S)-$$"
        [[ ! -e "$backup" && ! -L "$backup" ]] || return 1
        mv "$config_path" "$backup" || return 1
        echo "[nvim] Previous config saved at $backup"
    fi
    ln -s "$wt_main" "$config_path" || return 1
    echo "[nvim] Linked $config_path → $wt_main"
}

setup_nvim() {
    local wt_main="$HOME/projects/worktree/nvim/main"
    if [[ ! -d "$wt_main" ]]; then
        "$_COMMON_DIR/../wt" clone https://github.com/eduuh/nvim.git || return 1
    fi
    if [[ ! -f "$wt_main/init.lua" || ! -f "$wt_main/bootstrap.lua" ]]; then
        echo "[nvim] Config or bootstrap.lua missing in $wt_main." >&2
        return 1
    fi
    _setup_nvim_config || return 1

    (
        path=("$APP_BIN_DIR" "$HOME/.cargo/bin" $path)
        [[ -s "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
        [[ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]] && source "${NVM_DIR:-$HOME/.nvm}/nvm.sh"
        if ! command -v nvim >/dev/null 2>&1 ||
            ! nvim --headless -u NONE -c "lua if vim.fn.has('nvim-0.12') == 0 then vim.cmd('cquit 1') end" -c 'qall!'; then
            case "$(detect_distro)" in
                darwin) brew install neovim ;;
                termux) pkg install -y neovim ;;
                *) install_neovim ;;
            esac || return 1
        fi
        local bin
        for bin in nvim git cc make node npm; do
            command -v "$bin" >/dev/null 2>&1 || {
                echo "[nvim] Required command missing: $bin" >&2
                return 1
            }
        done
        nvim --headless -u NONE -c "lua if vim.fn.has('nvim-0.12') == 0 then vim.cmd('cquit 1') end" -c 'qall!' || {
            echo "[nvim] Neovim 0.12 or newer is required." >&2
            return 1
        }
        if ! command -v tree-sitter >/dev/null 2>&1; then
            if [[ "${TARGET:-}" == "termux" ]]; then
                cargo install --locked --root "$HOME/.local" tree-sitter-cli || return 1
            else
                npm install --global --prefix "$HOME/.local" tree-sitter-cli || return 1
            fi
        fi
        cd "$wt_main" || return 1
        # Mason starts at VimEnter; running bootstrap earlier blocks that event.
        if ! nvim --headless -c 'autocmd VimEnter * ++once luafile bootstrap.lua'; then
            local magenta="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/lazy/magenta.nvim"
            [[ -f "$magenta/package.json" && ! -f "$magenta/dist/magenta.mjs" ]] || return 1
            # Repair an upstream lockfile mismatch only when its bundle is missing.
            ( cd "$magenta" && npm install --omit=dev --no-audit --no-fund && npm run build ) || return 1
            nvim --headless -c 'autocmd VimEnter * ++once luafile bootstrap.lua' || return 1
        fi
        nvim --headless -c "lua if vim.v.errmsg ~= '' then print(vim.v.errmsg); vim.cmd('cquit 1') end" -c 'qall!'
    )
}

# Provision one branch-notes-style repo on Windows + symlink under ~/projects/.
#
# Usage: _setup_one_branch_notes_repo <name> [remote_url]
# If a remote URL is provided and the target has no .git yet, the repo is
# cloned from it. Otherwise the target is initialized as an empty repo.
_setup_one_branch_notes_repo() {
    local name="$1"
    local remote="$2"
    local win_dir target link
    win_dir=$(_windows_projects_dir) || { track_failure "$name" "Could not resolve Windows projects dir"; return 1; }
    target="$win_dir/$name"
    link="$HOME/projects/$name"

    mkdir -p "$win_dir" || { track_failure "$name" "Failed to create $win_dir"; return 1; }

    if [ ! -d "$target/.git" ]; then
        if [ -n "$remote" ]; then
            echo "[$name] Cloning from $remote → $target..."
            git clone "$remote" "$target" || {
                track_failure "$name" "Failed to clone $remote"
                return 1
            }
            git -C "$target" config core.filemode false
        else
            echo "[$name] Initializing repo at $target..."
            mkdir -p "$target"
            (cd "$target" && git init -b main >/dev/null && git config core.filemode false) || {
                track_failure "$name" "Failed to git init $target"
                return 1
            }
        fi
    fi

    if [ -L "$link" ]; then
        return 0
    fi
    if [ -e "$link" ]; then
        track_failure "$name" "$link exists and is not a symlink — refusing to overwrite"
        return 1
    fi
    ln -s "$target" "$link" && echo "[$name] Symlinked $link → $target"
}

# Provision a branch-notes repo, picking the right layout for the platform: WSL
# keeps the data on the Windows side (symlinked into ~/projects) so Windows-side
# editors can reach it, native Linux/macOS clones straight into ~/projects/<name>.
#
# The private setup-personal-repos.sh supplies the name and remote under --personal,
# keeping private repo names out of this public repo.
#
# Usage: setup_branch_notes_repo <name> <remote_url>
setup_branch_notes_repo() {
    local name="$1" remote="$2"
    if [[ -z "$name" ]]; then
        track_failure "branch-notes" "setup_branch_notes_repo needs a repo name"
        return 1
    fi
    if _is_wsl; then
        _setup_one_branch_notes_repo "$name" "$remote"
    else
        _setup_branch_notes_native "$name" "$remote"
    fi
}

# Native (non-WSL) branch-notes provisioning: clone the repo into ~/projects/<name>.
# workspan may have already created that dir (it writes per-host note folders there before
# this runs); if so, adopt it in place — git init + remote + fetch — so the local
# notes become tracked/pushable rather than failing on a non-empty clone target.
_setup_branch_notes_native() {
    local name="$1" remote="$2"
    local target="$HOME/projects/$name"

    if [ -d "$target/.git" ]; then
        echo "[$name] Already a git repo at $target."
        return 0
    fi

    mkdir -p "$HOME/projects"

    if [ ! -e "$target" ]; then
        echo "[$name] Cloning from $remote → $target..."
        git clone "$remote" "$target" || { track_failure "$name" "Failed to clone $remote"; return 1; }
        git -C "$target" config core.filemode false
        return 0
    fi

    # Target exists but isn't a git repo (e.g. workspan created it). Adopt it: init,
    # wire the remote, and fetch/checkout the default branch without discarding
    # the local files already there.
    echo "[$name] $target exists but is not a git repo — adopting it (git init + remote)..."
    git -C "$target" init -b main >/dev/null || { track_failure "$name" "Failed to git init $target"; return 1; }
    git -C "$target" config core.filemode false
    if ! git -C "$target" remote get-url origin >/dev/null 2>&1; then
        git -C "$target" remote add origin "$remote"
    fi
    if ! git -C "$target" fetch origin >/dev/null 2>&1; then
        track_failure "$name" "Failed to fetch $remote into adopted $target"
        return 1
    fi
    local def
    def=$(git -C "$target" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
    def="${def:-main}"
    # Point local branch at origin's tip; local note files stay as working-tree
    # changes to review/commit, nothing is overwritten or deleted.
    git -C "$target" checkout -B "$def" --track "origin/$def" 2>/dev/null \
        || git -C "$target" branch --set-upstream-to="origin/$def" "$def" 2>/dev/null || true
    echo "[$name] Adopted $target (remote origin → $remote, branch $def)."
}

# personal-notes is the private repo the rest of the setup hangs off: the stow
# tree (setup_personal_notes_stow) and personal repo setup script read from it.
# So it is cloned on EVERY setup run rather than only inside clone_repos —
# that step runs detached and is skipped
# once its `projects` marker is recorded, which would leave a machine that
# missed it once permanently without personal-notes.
#
# HTTPS, not SSH, and authenticated through `gh`: the only SSH key on a work
# machine belongs to the work GitHub account, which cannot see this repo, so an
# SSH clone dies with "Repository not found". gh already holds the eduuh token.
PERSONAL_NOTES_REMOTE="${PERSONAL_NOTES_REMOTE:-https://github.com/eduuh/personal-notes.git}"

# Clone (or update) personal-notes and re-stow it. Idempotent — safe for step_always.
#
# The gh credential helper is forced on via GIT_CONFIG_* rather than relying on
# ~/.gitconfig, so this works before the dotfiles are stowed and can't be hijacked
# by whatever credential manager the host has configured.
ensure_personal_notes() {
    mkdir -p ~/projects

    # A file:// remote (tests) needs no auth; anything on github.com does.
    if [[ "$PERSONAL_NOTES_REMOTE" == https://github.com/* ]]; then
        _use_gh_personal_credentials || return 1
    fi

    if ! _clone_single_repo "$PERSONAL_NOTES_REMOTE"; then
        track_failure "personal-notes" "Failed to clone/update $PERSONAL_NOTES_REMOTE"
        return 1
    fi
    setup_personal_notes_stow
}

# workspan's notes store. Same HTTPS-through-gh reasoning as personal-notes above: it is
# private to the eduuh account, so a work machine's SSH key cannot see it.
BRANCH_NOTES_REMOTE="${BRANCH_NOTES_REMOTE:-https://github.com/eduuh/branch-notes.git}"

# Clone (or update) branch-notes. Idempotent — safe for step_always.
#
# It runs BEFORE the workspan step, and not from clone_repos, for the same reason
# personal-notes does: workspan writes into ~/projects/branch-notes as soon as it is
# installed (install.sh runs it), so a clone deferred to the background
# projects step always arrives second and finds a non-repo directory sitting there.
# Nothing cloned this repo at all before, which is how a fresh machine ended up
# taking branch notes that were never committed anywhere.
ensure_branch_notes() {
    mkdir -p ~/projects

    if [[ "$BRANCH_NOTES_REMOTE" == https://github.com/* ]]; then
        _use_gh_personal_credentials || return 1
    fi

    if ! _clone_single_repo "$BRANCH_NOTES_REMOTE"; then
        track_failure "branch-notes" "Failed to clone/update $BRANCH_NOTES_REMOTE"
        return 1
    fi
}

# A completed run also satisfies every smaller shape it contains.
_projects_mark_done() {
    _step_mark_done projects
    [[ "$SETUP_PERSONAL" == "true" ]] && _step_mark_done projects-personal
    return 0
}

# Clone the long-tail project repos. personal-notes is deliberately NOT in this
# list: ensure_personal_notes clones it synchronously for the hooks below.
# Neovim is also synchronous, through setup_nvim in setup.sh.
clone_repos() {
    cd ~
    mkdir -p ~/projects ~/projects/bare ~/projects/worktree

    local REPOSITORIES=()
    if [ "$CODESPACES" = "true" ]; then
        REPOSITORIES=(
            "https://github.com/eduuh/dotfiles.git"
        )
    else
        # Toolchain — what every machine needs to be usable.
        REPOSITORIES=(
            "git@github.com:eduuh/dotfiles.git"
            "git@github.com:eduuh/eduuh.git"
            "git@github.com:eduuh/workspan.git"
            "git@github.com:eduuh/atlas.git"
        )

        # Windows-side applications. WSL only — they are meaningless on a native
        # Linux or mac box — but NOT behind --personal: this is the Windows half
        # of the machine's own config.
        if _is_wsl; then
            REPOSITORIES+=(
                "https://github.com/eduuh/win-dot.git"
                "https://github.com/eduuh/keyflow.git"
            )
        fi

        # Personal PROJECT repos that are themselves public — nothing to hide, so
        # the names stay here. They sit behind --personal; the private ones don't.
        # Private repos live in personal-notes' scripts/setup-personal-repos.sh instead,
        # so their names and URLs never appear in a public repo.
        if [[ "$SETUP_PERSONAL" == "true" ]]; then
            REPOSITORIES+=(
                "git@github.com:eduuh/bits-and-atoms.git"
                "git@github.com:eduuh/growatt_exporter.git"
                "git@github.com:eduuh/homelab.git"
            )
        fi
    fi

    # Collect failures from every background job for the WHOLE function, the sourced
    # personal hook included — it can run its own parallel `_clone_single_repo`
    # loops, so closing the window right after the loop below lost theirs: a run in
    # which six repos failed to clone reported only the two that happened to fail in
    # this loop, and the summary called the rest a success.
    local failures_file
    failures_file=$(mktemp "${TMPDIR:-/tmp}/dotfiles-clone-failures.XXXXXX")
    SETUP_FAILURES_FILE="$failures_file"

    echo "Cloning ${#REPOSITORIES[@]} repositories in parallel..."
    for REPO in "${REPOSITORIES[@]}"; do
        _clone_single_repo "$REPO" &
    done
    wait
    echo "All repository clones finished."

    # ensure_personal_notes runs synchronously before this function. Its private
    # repo hook runs on EVERY machine, not only under --personal: gating it left
    # private repos missing wherever the flag was never given. --personal now only
    # adds the public personal repos above. A machine without access to a private
    # repo reports that clone as a failure.
    _run_personal_setup_from_personal_notes

    SETUP_FAILURES_FILE=""
    _drain_failures "$failures_file"
    rm -f "$failures_file"
}

# After personal repos are cloned, source a personal-only-repo setup script from
# personal-notes if it exists. The script defines its own repo
# list and calls _clone_single_repo / workspan wt clone for each, so those repo names
# and URLs stay private instead of sitting in this public dotfiles repo. No-op if
# personal-notes isn't cloned or the script is absent.
_run_personal_setup_from_personal_notes() {
    local personal_script="${PERSONAL_SETUP_SCRIPT:-$HOME/projects/personal-notes/scripts/setup-personal-repos.sh}"
    if [[ ! -f "$personal_script" ]]; then
        return 0
    fi
    echo "Sourcing personal setup script: $personal_script"
    source "$personal_script"
    echo "Personal repo setup finished."
}

# TPM removed: workspan vendors its tmux plugins (tmux-resurrect + tmux-continuum) in-repo and
# sources them directly from its tmux.conf, so there is no plugin manager to bootstrap.
install_tmux_plugins() {
    echo "tmux plugins are bundled with workspan — nothing to install."
}

install_neovim() {
    echo "Installing Neovim from GitHub releases..."
    local install_dir="$HOME/.local/bin"
    mkdir -p "$install_dir"

    local arch=$(uname -m)
    local tarball="nvim-linux-${arch}.tar.gz"
    local url
    if [[ -n "${NVIM_VERSION:-}" ]]; then
        url="https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/${tarball}"
    else
        url="https://github.com/neovim/neovim/releases/latest/download/${tarball}"
    fi

    if ! curl -sL "$url" -o "/tmp/${tarball}"; then
        track_failure "neovim" "Failed to download Neovim"
        return 1
    fi

    tar -xzf "/tmp/${tarball}" -C /tmp
    # Install the FULL tree (binary + lib/parsers + share/nvim/runtime) under
    # ~/.local so nvim finds its matching runtime relative to the binary. Copying
    # only bin/nvim leaves it to fall back to a mismatched system runtime, which
    # breaks real configs (e.g. "module 'vim.uri' not found").
    local src="/tmp/nvim-linux-${arch}"
    mkdir -p "$install_dir" "$HOME/.local/lib" "$HOME/.local/share"
    # Remove first: cp follows a symlink at the target and would overwrite the
    # linked binary while leaving its runtime behind.
    rm -f "$install_dir/nvim"
    cp -af "$src/bin/nvim" "$install_dir/nvim"
    cp -af "$src/lib/."   "$HOME/.local/lib/"
    cp -af "$src/share/." "$HOME/.local/share/"
    chmod +x "$install_dir/nvim"
    rm -rf "/tmp/${tarball}" "$src"

    echo "Neovim $("$install_dir/nvim" --version | head -1) installed to $install_dir"
}

install_fzf() {
    echo "Installing fzf from GitHub releases..."
    local install_dir="$HOME/.local/bin"
    mkdir -p "$install_dir"

    local version="${FZF_VERSION:-}"
    if [[ -z "$version" ]]; then
        version=$(curl -s "https://api.github.com/repos/junegunn/fzf/releases/latest" | grep -Po '"tag_name": *"v\K[^"]*')
    fi
    if [[ -z "$version" ]]; then
        track_failure "fzf" "Failed to fetch fzf version"
        return 1
    fi

    local url="https://github.com/junegunn/fzf/releases/download/v${version}/fzf-${version}-linux_amd64.tar.gz"

    if ! curl -sL "$url" -o /tmp/fzf.tar.gz; then
        track_failure "fzf" "Failed to download fzf"
        return 1
    fi

    tar -xzf /tmp/fzf.tar.gz -C "$install_dir" fzf
    chmod +x "$install_dir/fzf"
    rm -f /tmp/fzf.tar.gz

    echo "fzf $("$install_dir/fzf" --version) installed to $install_dir"
}

# yq (mikefarah, v4): the self-hosted Actions runner's shell jobs need it, and it is the
# one runner tool the distro package lists did not already cover. Userspace binary, no
# sudo, so it also works on immutable Fedora Atomic. Skips when the pinned version is
# already in place, so re-running setup is a no-op.
install_yq() {
    local install_dir="$HOME/.local/bin" version="${YQ_VERSION:-}" arch
    if [[ -z "$version" ]]; then
        track_failure "yq" "YQ_VERSION is not set (versions.lock)"
        return 1
    fi
    if [[ "$("$install_dir/yq" --version 2>/dev/null)" == *" version $version" ]]; then
        echo "yq $version is already installed."
        return 0
    fi

    case "$(uname -m)" in
        x86_64)        arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) track_failure "yq" "No yq build for $(uname -m)"; return 1 ;;
    esac

    echo "Installing yq $version..."
    mkdir -p "$install_dir"
    local tmp
    tmp=$(mktemp "$install_dir/.yq.XXXXXX") || { track_failure "yq" "mktemp failed"; return 1; }
    if ! curl -fsSL "https://github.com/mikefarah/yq/releases/download/${version}/yq_linux_${arch}" -o "$tmp" \
        || ! chmod +x "$tmp" || ! "$tmp" --version &> /dev/null; then
        rm -f "$tmp"
        track_failure "yq" "Failed to download yq $version"
        return 1
    fi
    mv -f "$tmp" "$install_dir/yq"
    echo "$("$install_dir/yq" --version) installed to $install_dir"
}

# Re-run support: bring the system's own packages up to date. Runs before the packages
# step, so installs resolve against a current package database. Ubuntu, Debian and Termux already upgrade in
# their packages step. Omarchy goes through `omarchy update -y`, never bare pacman -Syu: it
# also runs Omarchy's migrations, AUR and mise updates, and with -y it never prompts or
# reboots (it prints a reminder when a reboot is due).
upgrade_system_packages() {
    local distro="$1"
    case "$distro" in
        arch)
            if command -v omarchy &> /dev/null; then
                echo "Upgrading the system with omarchy update..."
                omarchy update -y \
                    || track_failure "system-upgrade" "omarchy update failed (log: /tmp/omarchy-update.log)"
            else
                echo "Upgrading the system with pacman -Syu..."
                sudo pacman -Syu --noconfirm || track_failure "system-upgrade" "pacman -Syu failed"
            fi
            ;;
        fedora)
            if [[ -f /run/ostree-booted ]]; then
                echo "Staging an rpm-ostree upgrade (applies on the next reboot)..."
                sudo rpm-ostree upgrade || track_failure "system-upgrade" "rpm-ostree upgrade failed"
            else
                echo "Upgrading the system with dnf..."
                sudo dnf upgrade -y --refresh || track_failure "system-upgrade" "dnf upgrade failed"
            fi
            ;;
        darwin)
            echo "Upgrading Homebrew packages..."
            { brew update && brew upgrade; } || track_failure "system-upgrade" "brew upgrade failed"
            ;;
        *)
            echo "System packages on $distro are upgraded by the packages step."
            ;;
    esac
}

# Re-run support: keep the tools setup installed itself current. Pinned tools converge to
# versions.lock, so bumping a pin upgrades every machine on its next run. Unpinned tools
# run their own updater. Only copies setup put in place are touched (~/.local/bin,
# /usr/local/bin, ~/.nvm, $PNPM_HOME, rustup). A tool that came from the OS package
# manager or mise is left to upgrade_system_packages, so setup never plants a second copy.
update_installed_tools() {
    local bin="$HOME/.local/bin"

    # Pinned, installed by setup's own release downloads. A symlink is another
    # installer's (the nvim repo links its nightly here), so leave it alone.
    if [[ -x "$bin/nvim" && ! -L "$bin/nvim" && -n "${NVIM_VERSION:-}" ]] \
        && [[ "$("$bin/nvim" --version 2>/dev/null | head -1)" != "NVIM $NVIM_VERSION" ]]; then
        install_neovim
    fi
    if [[ -x "$bin/fzf" && -n "${FZF_VERSION:-}" ]] \
        && [[ "$("$bin/fzf" --version 2>/dev/null)" != "$FZF_VERSION "* ]]; then
        install_fzf
    fi
    if [[ -x /usr/local/bin/lazygit && -n "${LAZYGIT_VERSION:-}" ]] \
        && [[ "$(/usr/local/bin/lazygit --version 2>/dev/null)" != *"version=$LAZYGIT_VERSION,"* ]]; then
        LAZYGIT_FORCE=1 install_lazygit
    fi

    # Rust: the default toolchain converges to RUST_TOOLCHAIN.
    if command -v rustup &> /dev/null && [[ -n "${RUST_TOOLCHAIN:-}" ]] \
        && [[ "$(rustup default 2>/dev/null)" != "$RUST_TOOLCHAIN"-* ]]; then
        echo "Switching the default Rust toolchain to $RUST_TOOLCHAIN..."
        { rustup toolchain install "$RUST_TOOLCHAIN" && rustup default "$RUST_TOOLCHAIN"; } \
            || track_failure "rust" "Failed to switch to Rust $RUST_TOOLCHAIN"
    fi

    # nvm: re-running its installer at the pinned tag upgrades it in place.
    local nvm_pkg="$HOME/.nvm/package.json"
    if [[ -r "$nvm_pkg" && -n "${NVM_VERSION:-}" ]] \
        && ! grep -q "\"version\": \"${NVM_VERSION#v}\"" "$nvm_pkg"; then
        echo "Upgrading nvm to $NVM_VERSION..."
        curl -fsSL "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh" \
            | NVM_DIR="$HOME/.nvm" bash -s -- --no-use --silent \
            || track_failure "nvm" "Failed to upgrade nvm to $NVM_VERSION"
    fi

    # pnpm, from the get.pnpm.io install.
    local pnpm_home
    case "$(uname -s)" in
        Darwin) pnpm_home="$HOME/Library/pnpm" ;;
        *)      pnpm_home="$HOME/.local/share/pnpm" ;;
    esac
    if [[ -x "$pnpm_home/pnpm" && -n "${PNPM_VERSION:-}" ]] \
        && [[ "$("$pnpm_home/pnpm" --version 2>/dev/null)" != "$PNPM_VERSION" ]]; then
        echo "Updating pnpm to $PNPM_VERSION..."
        "$pnpm_home/pnpm" self-update "$PNPM_VERSION" \
            || track_failure "pnpm" "Failed to update pnpm to $PNPM_VERSION"
    fi

    # Unpinned: each tool's own updater, for copies setup installed.
    if [[ -x "$bin/claude" ]]; then
        "$bin/claude" update || track_failure "claude-code" "claude update failed"
    fi
    if command -v npm &> /dev/null; then
        local npm_bin
        npm_bin="$(npm prefix -g 2>/dev/null)/bin"
        if [[ -x "$npm_bin/copilot" ]]; then
            npm install -g @github/copilot@latest \
                || track_failure "copilot-cli" "Failed to update @github/copilot"
        fi
    fi
    if [[ -x "$bin/zoxide" ]]; then
        curl -sSfL https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh | sh \
            || track_failure "zoxide" "Failed to update zoxide"
    fi
    if [[ -x /usr/local/bin/starship ]]; then
        curl -sS https://starship.rs/install.sh | sh -s -- -y \
            || track_failure "starship" "Failed to update starship"
    fi
    if [[ -x /usr/local/bin/talosctl ]]; then
        curl -sL https://talos.dev/install | sh || track_failure "talosctl" "Failed to update talosctl"
    fi
}

install_lazygit() {
    # LAZYGIT_FORCE=1: update_installed_tools replacing an outdated copy setup installed.
    if [[ -z "${LAZYGIT_FORCE:-}" ]] && command -v lazygit &> /dev/null; then
        echo "LazyGit is already installed."
        return 0
    fi

    # macOS: installed via Brewfile, only need the Linux path
    echo "Installing LazyGit..."
    if ! command -v curl &> /dev/null; then
        echo "Installing curl..."
        sudo apt-get install -y curl || sudo pacman -S --noconfirm curl || {
            track_failure "lazygit" "Failed to install curl (required for lazygit)"
            return 0
        }
    fi

    local lazygit_version="${LAZYGIT_VERSION:-}"
    if [[ -z "$lazygit_version" ]]; then
        lazygit_version=$(curl -s "https://api.github.com/repos/jesseduffield/lazygit/releases/latest" | grep -Po '"tag_name": *"v\K[^"]*')
    fi
    if [[ -z "$lazygit_version" ]]; then
        track_failure "lazygit" "Failed to fetch lazygit version"
        return 0
    fi

    local tmpdir
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' RETURN

    if curl -Lo "$tmpdir/lazygit.tar.gz" "https://github.com/jesseduffield/lazygit/releases/download/v${lazygit_version}/lazygit_${lazygit_version}_Linux_x86_64.tar.gz" && \
       tar xf "$tmpdir/lazygit.tar.gz" -C "$tmpdir" lazygit && \
       sudo install -D "$tmpdir/lazygit" -t /usr/local/bin/; then
        echo "LazyGit $lazygit_version installed."
    else
        track_failure "lazygit" "Failed to download/install lazygit"
    fi
}

install_zoxide() {
    if command -v zoxide &> /dev/null; then
        echo "zoxide is already installed."
        return 0
    fi

    # macOS: installed via Brewfile, only need the Linux path
    echo "Installing zoxide..."
    if ! curl -sSfL https://raw.githubusercontent.com/ajeetdsouza/zoxide/main/install.sh | sh; then
        track_failure "zoxide" "Failed to install zoxide via install script"
    else
        if [[ -d "$HOME/.local/bin" ]] && [[ ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
            export PATH="$HOME/.local/bin:$PATH"
        fi
    fi
}

install_starship() {
    if [[ $CODESPACES == "true" ]]; then
        echo "In a GitHub Codespace environment, skipping Starship installation."
        return 0
    fi

    if command -v starship &> /dev/null; then
        echo "Starship is already installed."
        return 0
    fi

    # macOS: installed via Brewfile, only need the Linux path
    echo "Installing Starship..."
    if ! curl -sS https://starship.rs/install.sh | sh -s -- -y; then
        track_failure "starship" "Failed to install starship"
    fi
}

install_claude_code() {
    if command -v claude &> /dev/null; then
        echo "Claude Code is already installed."
        return 0
    fi

    echo "Installing Claude Code..."
    if ! curl -fsSL https://claude.ai/install.sh | bash; then
        track_failure "claude-code" "Failed to install Claude Code"
    fi
}

# GitHub Copilot CLI. Nothing installed it before, yet the rest of the setup assumes
# it: .zshrc wraps `copilot` through workspan, the stow tree owns ~/.copilot, and
# `workspan mcp init copilot` writes configs for it. A fresh machine got all of that
# pointing at a binary that did not exist — `workspan agent launch: exec copilot: No such
# file or directory`.
#
# Homebrew has a cask; everywhere else it is the npm package, which needs the node
# that install_nvm provides — so call this after it.
install_copilot_cli() {
    if command -v copilot &> /dev/null; then
        echo "GitHub Copilot CLI is already installed."
        return 0
    fi

    echo "Installing GitHub Copilot CLI..."
    if [[ "$(uname)" == "Darwin" ]] && command -v brew &> /dev/null; then
        brew install --cask copilot-cli || track_failure "copilot-cli" "Failed to install copilot-cli cask"
        return 0
    fi

    if ! command -v npm &> /dev/null; then
        track_failure "copilot-cli" "npm not on PATH — cannot install @github/copilot"
        return 0
    fi

    if ! npm install -g @github/copilot; then
        track_failure "copilot-cli" "Failed to install @github/copilot"
    fi
}

install_rust() {
    if [[ $CODESPACES == "true" ]]; then
        echo "In a GitHub Codespace environment, skipping Rust installation."
        return 0
    fi

    if command -v rustc &> /dev/null && command -v cargo &> /dev/null; then
        echo "Rust is already installed."
        return 0
    fi

    echo "Installing Rust (toolchain ${RUST_TOOLCHAIN:-stable})..."
    if curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain "${RUST_TOOLCHAIN:-stable}"; then
        # Source the cargo environment for the current session
        [[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
    else
        track_failure "rust" "Failed to install Rust"
    fi
}

# sccache: compiler cache for Rust. The .zshrc/.bashrc build-cache block wires
# RUSTC_WRAPPER=sccache when the binary exists, so installing it here (prebuilt
# from GitHub → ~/.local/bin) is what actually turns the cache on for a fresh
# machine. Big win on clean/CI-path rebuilds (~8x); cross-worktree hits are
# limited because sccache's Rust key includes dependency paths.
install_sccache() {
    local ver="${SCCACHE_VERSION:-v0.16.0}"
    local install_dir="$APP_BIN_DIR"
    mkdir -p "$install_dir"

    if [[ -x "$install_dir/sccache" ]] && "$install_dir/sccache" --version 2>/dev/null | grep -q "${ver#v}"; then
        echo "sccache ${ver} already installed."
        return 0
    fi

    local os arch triple
    os="$(uname -s)"; arch="$(uname -m)"
    case "$os:$arch" in
        Linux:x86_64)          triple="x86_64-unknown-linux-musl" ;;
        Linux:aarch64|Linux:arm64) triple="aarch64-unknown-linux-musl" ;;
        Darwin:x86_64)         triple="x86_64-apple-darwin" ;;
        Darwin:arm64|Darwin:aarch64) triple="aarch64-apple-darwin" ;;
        *) track_failure "sccache" "Unsupported platform $os/$arch"; return 0 ;;
    esac

    local name="sccache-${ver}-${triple}"
    local url="https://github.com/mozilla/sccache/releases/download/${ver}/${name}.tar.gz"
    local tmpdir; tmpdir="$(mktemp -d)"

    if curl -fsSL "$url" -o "$tmpdir/sccache.tar.gz" && \
       tar -xzf "$tmpdir/sccache.tar.gz" -C "$tmpdir" && \
       install -m755 "$tmpdir/$name/sccache" "$install_dir/sccache"; then
        echo "$("$install_dir/sccache" --version) installed to $install_dir"
    else
        track_failure "sccache" "Failed to download/install sccache"
    fi
    rm -rf "$tmpdir"
}

# mold: fast drop-in linker. The build-cache rc block adds `-fuse-ld=mold` when
# the binary exists. gcc's -fuse-ld=mold needs an `ld.mold` alias on PATH, so we
# install BOTH `mold` and `ld.mold`. Linux-only (macOS has no free mold). After
# installing we functionally probe a trivial link; if it fails on this box we
# remove mold so the rc guard leaves the toolchain's default linker in place.
install_mold() {
    [[ "$(uname -s)" == "Linux" ]] || { echo "mold is Linux-only; skipping."; return 0; }
    local ver="${MOLD_VERSION:-2.41.0}"
    local install_dir="$APP_BIN_DIR"
    mkdir -p "$install_dir"

    if [[ -x "$install_dir/mold" && -x "$install_dir/ld.mold" ]] && \
       "$install_dir/mold" --version 2>/dev/null | grep -q "mold ${ver}"; then
        echo "mold ${ver} already installed."
        return 0
    fi

    local arch march
    arch="$(uname -m)"
    case "$arch" in
        x86_64)        march="x86_64-linux" ;;
        aarch64|arm64) march="aarch64-linux" ;;
        *) track_failure "mold" "Unsupported arch $arch"; return 0 ;;
    esac

    local name="mold-${ver}-${march}"
    local url="https://github.com/rui314/mold/releases/download/v${ver}/${name}.tar.gz"
    local tmpdir; tmpdir="$(mktemp -d)"

    if ! { curl -fsSL "$url" -o "$tmpdir/mold.tar.gz" && \
           tar -xzf "$tmpdir/mold.tar.gz" -C "$tmpdir" && \
           install -m755 "$tmpdir/$name/bin/mold" "$install_dir/mold" && \
           install -m755 "$tmpdir/$name/bin/mold" "$install_dir/ld.mold"; }; then
        track_failure "mold" "Failed to download/install mold"
        rm -rf "$tmpdir"; return 0
    fi
    rm -rf "$tmpdir"

    # Functional probe: only keep mold if it actually links on this toolchain.
    if command -v rustc &> /dev/null; then
        local probe; probe="$(mktemp -d)"
        echo 'fn main(){}' > "$probe/m.rs"
        if PATH="$install_dir:$PATH" RUSTFLAGS="-C link-arg=-fuse-ld=mold" \
             rustc "$probe/m.rs" -o "$probe/m" &> /dev/null; then
            echo "mold ${ver} installed to $install_dir (link probe OK)."
        else
            rm -f "$install_dir/mold" "$install_dir/ld.mold"
            echo "mold link probe failed on this toolchain; removed (default linker kept)."
        fi
        rm -rf "$probe"
    else
        echo "mold ${ver} installed to $install_dir (rustc absent; skipped link probe)."
    fi
}

# Cross-check the Workspan that install.sh just placed against what is actually published.
#
# Workspan follows a strict release rule: every merge to its main passes CI and is then built into a
# versioned GitHub Release for every platform, and `install.sh` only ever DOWNLOADS that release
# — it has no compile-from-source fallback. This machine therefore never needs a Rust toolchain
# to run Workspan, and that is the property worth checking, because the ways it silently breaks all
# look like success: a `gh` that is not logged in (the repo is private, so an anonymous fetch
# 404s), an older hand-built binary still sitting first on PATH, or a release whose build for
# this platform failed so the newest assets are for someone else's.
#
# Advisory by design. It reports drift, it does not fail the setup: install.sh already errored
# loudly if the download itself failed, and a machine that is one release behind still works.
verify_workspan_release() {
    local workspan="$APP_BIN_DIR/workspan" version installed_sha tag release_sha

    if [[ ! -x "$workspan" ]]; then
        track_failure "workspan" "no Workspan binary at $workspan after install.sh"
        return 1
    fi
    if ! version=$("$workspan" --version 2>/dev/null); then
        # Nearly always a GNU/Linux box whose glibc is older than the one the release was linked
        # against. The binary exists and is executable; it just cannot run here.
        track_failure "workspan" "installed Workspan will not run: $workspan --version failed"
        return 1
    fi
    echo "[workspan] installed: $version"

    if ! command -v gh &> /dev/null; then
        echo "[workspan] gh not installed — skipping the published-release cross-check"
        return 0
    fi

    if ! tag=$(gh release view -R eduuh/workspan --json tagName -q .tagName 2>/dev/null) || [[ -z "$tag" ]]; then
        echo "[workspan] could not read the latest release (gh not authenticated?) — skipping the cross-check"
        return 0
    fi
    release_sha=$(gh release view -R eduuh/workspan --json targetCommitish -q .targetCommitish 2>/dev/null)

    # `workspan 0.5.1 (git de967f24a5ca, built …)` → `de967f24a5ca`
    installed_sha="${version#*\(git }"
    installed_sha="${installed_sha%%,*}"

    # Compare on the shorter abbreviation: the release records a full sha, `workspan --version` a
    # 12-character one, and one is a prefix of the other whenever they are the same commit.
    if [[ -n "$release_sha" && -n "$installed_sha" && "$release_sha" == "$installed_sha"* ]]; then
        echo "[workspan] matches the published release $tag"
    else
        echo "[workspan] NOTE: installed Workspan is not the latest release ($tag, ${release_sha:0:12})."
        echo "[workspan]       Re-run with an authenticated gh, or check that $tag has an asset for this platform:"
        echo "[workspan]       gh release view $tag -R eduuh/workspan"
    fi
}

# Keyflow (Linux): clone + build the remapper unattended. The keyboard layout lives only in
# the keyflow repo (src/config.json). The root install that grabs the keyboard is
# deliberately NOT automated — it changes input capture, so it stays an attended step run
# from the keyflow repo. Kanata is not used on Linux.
setup_keyflow_linux() {
    local wt_main="$HOME/projects/worktree/keyflow/main"
    local bin="$wt_main/builds/Linux-Release/release/bin/keyflow"

    if [[ ! -d "$wt_main" ]]; then
        local url="https://github.com/eduuh/keyflow.git"
        if _is_private_eduuh_repo "$url"; then
            _use_gh_personal_credentials || return 1
        fi
        url=$(_resolve_repo_remote "$url")
        echo "[keyflow] cloning ($url)…"
        "$_COMMON_DIR/../wt" clone "$url" || { track_failure "keyflow" "clone failed: $url"; return 1; }
    fi

    if [[ ! -x "$bin" ]]; then
        echo "[keyflow] building release binary…"
        if ! { cmake -S "$wt_main" -B "$wt_main/builds/Linux-Release" -DCMAKE_BUILD_TYPE=Release &&
            cmake --build "$wt_main/builds/Linux-Release" --target keyflow --parallel "$(nproc)"; }; then
            track_failure "keyflow" "build failed (needs cmake, pkg-config, libevdev)"; return 1
        fi
    fi
    "$bin" --validate "$wt_main/src/config.json" || {
        track_failure "keyflow" "src/config.json failed validation"; return 1; }

    if [[ -e /etc/systemd/system/keyflow.service ]]; then
        echo "[keyflow] service installed ($(systemctl is-enabled keyflow.service 2>/dev/null), $(systemctl is-active keyflow.service 2>/dev/null))"
        echo "[keyflow] layout changes: cd $wt_main && python3 -I scripts/linux/deploy-config.py"
    else
        echo "[keyflow] built. Install the service (attended), see $wt_main/docs/LINUX_SERVICE.md:"
        echo "           cd $wt_main && sudo python3 -I scripts/linux/install.py --binary $bin --config src/config.json --device /dev/input/by-path/<keyboard>-event-kbd"
    fi
}

setup_workspan() {
    # Workspan ships the workspace CLI + workspan-mcp server and (full install) owns the tmux
    # config: ~/.tmux.conf → workflow/tmux.conf plus ~/.config/bn/{repo,workspan}. It used to
    # be a submodule built by dotfiles; now it's an external setup repo — clone it and
    # run its own install.sh (see setup_repo). install.sh registers workspan-mcp for Claude
    # Code + Copilot and DOWNLOADS the prebuilt release via authenticated `gh`. Releases are
    # cut automatically: every merge to Workspan's main that passes CI is built for every
    # platform and published as vX.Y.Z. When no usable release exists (the release run
    # failed, or nothing is published yet), setup_repo falls back to ./build.sh, which
    # compiles the checkout with the rustup toolchain the rust step installed.
    # BN_BIN_DIR keeps the install off ~/.bin (stow-managed) → ~/.local/bin, first on
    # PATH. Codespaces get --core (no tmux layer).
    export BN_BIN_DIR="$APP_BIN_DIR"
    local -x SETUP_REPO_BUILD_FALLBACK=build.sh
    if [[ "$CODESPACES" == "true" ]]; then
        setup_repo "https://github.com/eduuh/workspan.git" --core || return 1
    else
        setup_repo "git@github.com:eduuh/workspan.git" || return 1
        reload_tmux_config
    fi
    verify_workspan_release
}

# A tmux server started before install.sh linked ~/.tmux.conf keeps whatever it loaded at
# start (Omarchy's ~/.config/tmux/tmux.conf on a fresh machine), so none of workspan's bindings
# apply until it restarts. Load the new config into it now.
reload_tmux_config() {
    tmux info &> /dev/null || return 0   # no server running: the next one reads it itself
    [[ -e "$HOME/.tmux.conf" ]] || return 0
    if tmux source-file "$HOME/.tmux.conf"; then
        echo "[tmux] reloaded ~/.tmux.conf into the running server"
    else
        track_failure "tmux" "Failed to reload ~/.tmux.conf into the running tmux server"
    fi
}

install_playwright() {
    if command -v playwright &> /dev/null; then
        echo "Playwright is already installed."
    else
        echo "Installing Playwright..."
        if ! npm install -g playwright; then
            track_failure "playwright" "Failed to install Playwright"
            return 0
        fi
    fi

    install_playwright_browsers
    install_playwright_cli
}

# `playwright-cli` is the terminal driver for Playwright MCP commands, and the
# hard prerequisite of the playwright-edge-dev / playwright-edge-production
# skills (`~/.bn/config/repo/config/scripts/edge-cdp-wsl` exits 1 without it).
# The bare `playwright-cli` npm package is the DEPRECATED pre-1.0 CLI — the
# binary comes from `@playwright/cli`, which is what provides
# `bin: { playwright-cli: ... }`. Installing the wrong one gets you a command of
# the same name with a completely different interface.
install_playwright_cli() {
    if command -v playwright-cli &> /dev/null; then
        echo "playwright-cli is already installed."
        return 0
    fi

    echo "Installing playwright-cli (@playwright/cli)..."
    if ! npm install -g @playwright/cli; then
        track_failure "playwright-cli" "Failed to install @playwright/cli"
    fi
}

# The npm package alone is not a usable dependency — the browsers are a separate
# download, and that download is what actually fails. Playwright refuses to fetch
# on a host OS it does not recognise:
#     Playwright does not support chromium on ubuntu26.04-x64
# The escape hatch is PLAYWRIGHT_HOST_PLATFORM_OVERRIDE, and its value MUST carry
# the arch suffix — plain `ubuntu24.04` is still rejected, `ubuntu24.04-x64` is
# accepted and pulls the fallback build. Verified on Ubuntu 26.04 / Playwright
# 1.57 (2026-09-04).
install_playwright_browsers() {
    if [[ "$CODESPACES" == "true" ]]; then
        echo "In a GitHub Codespace environment, skipping Playwright browsers."
        return 0
    fi

    if ls "$HOME/.cache/ms-playwright"/chromium_headless_shell-* &> /dev/null; then
        echo "Playwright browsers are already downloaded."
        return 0
    fi

    echo "Downloading Playwright browsers..."
    if playwright install chromium-headless-shell chromium; then
        return 0
    fi

    # Only retry with an override where the fallback build is actually right:
    # Linux on x86_64. Anywhere else, a wrong override would fetch a wrong binary.
    if [[ "$(uname -s)" != "Linux" || "$(uname -m)" != "x86_64" ]]; then
        track_failure "playwright-browsers" "Failed to download Playwright browsers"
        return 0
    fi

    echo "Host OS not recognised by Playwright; retrying as ubuntu24.04-x64..."
    if ! PLAYWRIGHT_HOST_PLATFORM_OVERRIDE=ubuntu24.04-x64 \
        playwright install chromium-headless-shell chromium; then
        track_failure "playwright-browsers" "Failed to download Playwright browsers"
    fi
}

install_pnpm() {
    if [[ $CODESPACES == "true" ]]; then
        echo "In a GitHub Codespace environment, skipping PNPM installation."
        return 0
    fi

    if command -v pnpm &> /dev/null; then
        echo "PNPM is already installed."
        return 0
    fi

    echo "Installing PNPM..."
    # Override any inherited PNPM_HOME (e.g. a macOS path leaking into a Linux
    # shell from a shared .zshrc) so the installer writes to the correct
    # per-OS location.
    case "$(uname -s)" in
        Darwin) export PNPM_HOME="$HOME/Library/pnpm" ;;
        *)      export PNPM_HOME="$HOME/.local/share/pnpm" ;;
    esac
    # The get.pnpm.io installer honours $PNPM_VERSION; export it so the piped sh sees it.
    [[ -n "${PNPM_VERSION:-}" ]] && export PNPM_VERSION
    if curl -fsSL https://get.pnpm.io/install.sh | sh -s -- -y; then
        case ":$PATH:" in
            *":$PNPM_HOME:"*) ;;
            *) export PATH="$PNPM_HOME:$PATH" ;;
        esac
    else
        track_failure "pnpm" "Failed to install PNPM"
    fi
}

install_dotnet11() {
    local install_dir="$HOME/.local/share/dotnet11"
    local installer result=0

    if ! [[ -x "$install_dir/dotnet" ]] ||
        ! "$install_dir/dotnet" --list-sdks | grep -qF "$DOTNET11_VERSION ["; then
        installer=$(mktemp) || return 1
        if ! { curl -fsSL https://dot.net/v1/dotnet-install.sh -o "$installer" &&
            bash "$installer" --version "$DOTNET11_VERSION" \
                --install-dir "$install_dir" --no-path; }; then
            result=1
        fi
        rm -f -- "$installer"
        (( result == 0 )) || return "$result"
    fi

    mkdir -p "$APP_BIN_DIR" || return 1
    ln -sfn "$install_dir/dotnet" "$APP_BIN_DIR/dotnet11" || return 1
    "$APP_BIN_DIR/dotnet11" --version
}

install_talosctl() {
    # Skip on WSL - talosctl should be installed on Windows host
    if grep -qi microsoft /proc/version 2>/dev/null; then
        echo "Skipping talosctl on WSL (install on Windows host instead)."
        return 0
    fi

    # Skip on Fedora — not part of the Fedora toolset, and the upstream installer
    # (talos.dev/install) lacks a working checksum path there.
    if [[ "$(detect_distro)" == "fedora" ]]; then
        echo "Skipping talosctl on Fedora."
        return 0
    fi

    if command -v talosctl &> /dev/null; then
        echo "talosctl is already installed."
        return 0
    fi

    echo "Installing talosctl..."
    if ! curl -sL https://talos.dev/install | sh; then
        track_failure "talosctl" "Failed to install talosctl"
    fi
}

setup_python() {
    if [[ $CODESPACES == "true" ]]; then
        echo "In a GitHub Codespace environment, skipping Python setup."
        return 0
    fi

    if [[ "${SETUP_PYTHON:-0}" != "1" ]]; then
        echo "Skipping Python setup (set SETUP_PYTHON=1 to enable)."
        return 0
    fi

    echo "Setting up Python environment..."
    local venv_dir="$HOME/.local/state/python3"
    if [ -d "$venv_dir" ] && ! "$venv_dir/bin/python3" -m pip --version &> /dev/null; then
        echo "Existing venv is missing pip — recreating."
        rm -rf "$venv_dir"
    fi
    if [ -d "$venv_dir" ]; then
        echo "Python virtual environment already exists."
        source "$venv_dir/bin/activate"
    else
        echo "Creating Python virtual environment..."
        if ! python3 -m venv "$venv_dir"; then
            track_failure "python" "Failed to create Python virtual environment"
            return 0
        fi
        source "$venv_dir/bin/activate"
    fi

    if ! pip install --upgrade pip pynvim requests; then
        track_failure "python" "Failed to install Python packages (pip, pynvim, requests)"
    fi
}

install_nvm() {
    if [ -s "$HOME/.nvm/nvm.sh" ]; then
        echo "NVM is already installed."
        return 0
    fi

    echo "Installing NVM..."
    # The installer defaults to $XDG_CONFIG_HOME/nvm when that is set, but
    # .zshrc and the sourcing below expect ~/.nvm. It needs the dir to exist.
    export NVM_DIR="$HOME/.nvm"
    mkdir -p "$NVM_DIR"
    if ! curl -o- "https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION:-v0.40.1}/install.sh" | bash -s -- --no-use --silent; then
        track_failure "nvm" "Failed to install NVM"
        return 0
    fi

    [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
    [ -s "$NVM_DIR/bash_completion" ] && . "$NVM_DIR/bash_completion"

    if ! nvm install --lts; then
        track_failure "nvm" "Failed to install Node.js LTS via NVM"
    fi
}

# Directories that hold BOTH tracked config and runtime state written by the tool
# that owns them. Stow "folds" a directory into a single symlink when the target
# doesn't exist yet — so ~/.copilot became a link straight into the git repo and
# Copilot wrote its session store, command history and sqlite WALs into version
# control. Pre-creating them as real directories forces stow to link the tracked
# children individually and leaves the runtime files in $HOME where they belong.
STOW_NO_FOLD_DIRS=(.copilot)

# Undo an existing fold: ~/<dir> is a symlink INTO the dotfiles repo, so every
# runtime file the owning tool wrote landed in git. Replace the link with a real
# directory and move the untracked files back out of the repo. Tracked files stay
# put and get re-linked by the stow that follows.
_unfold_stow_dir() {
    local d="$1" link="$HOME/$1" target name f
    [[ -L "$link" ]] || return 0
    target=$(cd "$link" 2>/dev/null && pwd -P) || return 0
    # Only touch links that point into a git repo — that's the fold we caused.
    git -C "$target" rev-parse --git-dir >/dev/null 2>&1 || return 0

    echo "→ un-folding ~/$d (symlink into $target)"
    rm "$link" || { track_failure "stow-unfold" "could not remove $link"; return 1; }
    mkdir -p "$link"

    for f in "$target"/*(ND) "$target"/.*(ND); do
        name="${f:t}"
        [[ "$name" == "." || "$name" == ".." ]] && continue
        # Tracked, or a directory containing tracked files → belongs to the repo.
        [[ -n "$(git -C "$target" ls-files -- "$name" 2>/dev/null | head -1)" ]] && continue
        mv "$f" "$link/$name" && echo "    moved $name out of the repo → ~/$d/$name"
    done
}

# Pre-create the real directories so stow links their tracked children
# individually instead of folding the whole directory into one symlink.
_prevent_stow_folding() {
    local d
    for d in "${STOW_NO_FOLD_DIRS[@]}"; do
        _unfold_stow_dir "$d"
        mkdir -p "$HOME/$d"
    done
}

# stow -t $HOME <package>, but conflict-tolerant.
#
# It used to run with --adopt, which does the OPPOSITE of what you want here:
# on a conflict it moves the machine's existing file INTO the repo, overwriting
# the tracked version. That silently reverted committed dotfiles (it ate the
# sccache/mold block from .bashrc and gutted .zshenv's PATH export) and left the
# damage staged for the next commit. The repo is the source of truth, so back the
# local file up instead and let the tracked version win.
_stow_with_backup() {
    local stow_dir="$1" package="$2" label="$3"
    shift 3
    cd "$stow_dir" || { track_failure "$label" "no such directory: $stow_dir"; return 1; }

    local out
    if out=$(stow -vt "$HOME" "$@" "$package" 2>&1); then
        [[ -n "$out" ]] && print -r -- "$out"
        return 0
    fi
    print -r -- "$out"

    # Conflicting paths (relative to $HOME), in BOTH of stow's wordings. Only the
    # 2.4.x one was matched before, so on Ubuntu 24.04 — which ships stow 2.3.1 —
    # every conflict looked unrecoverable and the whole $HOME tree failed to stow
    # over a stock /root/.bashrc.
    #   2.4.x: "cannot stow <pkg file> over existing target <path> since …"
    #   2.3.x: "  * existing target is neither a link nor a directory: <path>"
    #          "  * existing target is not owned by stow: <path>"
    local -a conflicts
    conflicts=(${(f)"$(print -r -- "$out" | sed -n \
        -e 's/.*over existing target \(.*\) since.*/\1/p' \
        -e 's/.*existing target is neither a link nor a directory: \(.*\)$/\1/p' \
        -e 's/.*existing target is not owned by stow: \(.*\)$/\1/p')"})
    if (( ${#conflicts} == 0 )); then
        track_failure "$label" "stow failed for $package (no recoverable conflicts)"
        return 1
    fi

    local stamp c
    stamp=$(date +%Y%m%d%H%M%S)
    for c in $conflicts; do
        [[ -e "$HOME/$c" && ! -L "$HOME/$c" ]] || continue
        if mv "$HOME/$c" "$HOME/$c.bak-$stamp"; then
            echo "  backed up ~/$c → ~/$c.bak-$stamp (the repo version wins)"
        fi
    done

    if ! stow -vt "$HOME" "$@" "$package"; then
        track_failure "$label" "stow failed for $package after backing up conflicts"
        return 1
    fi
}

setup_hyprland() {
    local dotfiles_dir="$1" hypr_dir="$HOME/.config/hypr"
    command -v omarchy &> /dev/null || return 0

    mkdir -p "$hypr_dir" || return 1
    _stow_with_backup "$dotfiles_dir/config/stow" hypr "hyprland" || return 1

    # Omarchy refresh writes through symlinks. Keep its known entry point a
    # generated regular file so a reset cannot overwrite the tracked loader.
    local entry="$hypr_dir/hyprland.lua"
    local loader='dofile(os.getenv("HOME") .. "/.config/hypr/dotfiles.lua")'
    if [[ -f "$entry" && ! -L "$entry" && "$(< "$entry")" == "$loader" ]]; then
        return 0
    fi

    local tmp
    tmp=$(mktemp "$hypr_dir/hyprland.lua.XXXXXX") || return 1
    if [[ -e "$entry" || -L "$entry" ]]; then
        if ! cp -L -- "$entry" "$entry.bak-$(date +%Y%m%d%H%M%S%N)"; then
            rm -f -- "$tmp"
            track_failure "hyprland" "Failed to back up $entry"
            return 1
        fi
    fi
    if ! { print -r -- "$loader" > "$tmp" && chmod 644 "$tmp" && mv -- "$tmp" "$entry"; }; then
        rm -f -- "$tmp"
        track_failure "hyprland" "Failed to install $entry"
        return 1
    fi
}

# Keep the Omarchy dock out of sight without breaking the app launcher. The launcher
# (Super+Space, Super+Alt+Space) is the dock plugin's app grid, `omarchy-shell
# omarchy.dock apps`, so disabling the plugin removes the launcher too. The dock bar only
# shows on floating workspaces, which this config never creates (see hypr/dotfiles.lua);
# hidden visibility covers any that appear anyway. shell.json is not stowed, because the omarchy
# CLI rewrites it and it holds per-machine state (tray, pinned apps), so both settings go
# through the CLI.
setup_omarchy_shell() {
    command -v omarchy &> /dev/null || return 0
    local shell_json="$HOME/.config/omarchy/shell.json"
    # Undo the earlier setup step that disabled the plugin and took the launcher with it.
    if jq -e '(.disabledPlugins // []) | index("omarchy.dock")' "$shell_json" &> /dev/null; then
        omarchy plugin enable omarchy.dock > /dev/null \
            || track_failure "omarchy-shell" "Failed to re-enable omarchy.dock (app launcher)"
    fi
    # Omarchy replaced `dock autohide on` with `dock visibility hidden`.
    if [ "$(omarchy dock visibility 2> /dev/null)" != hidden ]; then
        omarchy dock visibility hidden > /dev/null \
            || track_failure "omarchy-shell" "Failed to set dock visibility to hidden"
    fi
}

setup_symlinks() {
    # dotfiles is a bare+worktree repo: stow always from the main worktree so the
    # $HOME symlinks stay stable no matter which worktree you're editing in. Fall
    # back to a flat ~/projects/dotfiles for entrypoints that still clone flat.
    local dotfiles_dir=~/projects/worktree/dotfiles/main
    [ -d "$dotfiles_dir" ] || dotfiles_dir=~/projects/dotfiles

    echo "Stowing dotfiles from $dotfiles_dir..."
    _prevent_stow_folding
    # AGENTS.md/CLAUDE.md are this repo's agent instructions. Stowed, they would land in ~
    # and be loaded by every agent session under $HOME.
    _stow_with_backup "$dotfiles_dir" . "symlinks" --ignore='^config($|/)' \
        --ignore='^(AGENTS|CLAUDE)\.md$' || return 1

    setup_hyprland "$dotfiles_dir" || return 1
    setup_omarchy_shell
    if command -v google-chrome-stable &> /dev/null; then
        _stow_with_backup "$dotfiles_dir/config/stow" google-chrome "google-chrome" || return 1
    fi
    trim_autostart
    if [ -x /opt/1Password/1password ]; then
        # A real directory, so stow links the file rather than folding the whole dir.
        mkdir -p "$HOME/.config/environment.d" || return 1
        _stow_with_backup "$dotfiles_dir/config/stow" 1password "1password" || return 1
        check_1password_settings
    fi
    cd "$dotfiles_dir" || return 1
}

setup_terminal_picker() {
    local guard="$HOME/.config/kitty/tmux-guard.conf"
    if [[ -f "$guard" ]] && command -v tmux >/dev/null; then
        local config="$HOME/.config/tmux/tmux.conf"
        local source_guard='source-file -q ~/.config/kitty/tmux-guard.conf'
        mkdir -p "${config:h}" || return 1
        if [[ ! -L "$config" ]] && ! grep -Fqx "$source_guard" "$config" 2>/dev/null; then
            printf '\n%s\n' "$source_guard" >> "$config" || return 1
        fi
        if tmux list-sessions >/dev/null 2>&1; then
            tmux source-file "$guard" || return 1
        fi
    fi
    local dir="$HOME/.config/ghostty"
    local include='config-file = "~/.config/ghostty/tmux-picker.conf"'
    [[ -f "$dir/tmux-picker.conf" ]] || return 0
    touch "$dir/config" || return 1
    grep -Fqx "$include" "$dir/config" \
        || printf '\n%s\n' "$include" >> "$dir/config"
}

# Only Tailscale and 1Password start at login. 1Password stays because its SSH agent
# signs git commits. Apps re-add their own entries when you turn "start at login" back
# on, so this runs on every setup.
trim_autostart() {
    local dir="$HOME/.config/autostart" entry
    [[ "$(uname -s)" == Linux && -d "$dir" ]] || return 0
    for entry in "$dir"/*.desktop(N); do
        [[ "${entry:t:l}" == *(tailscale|1password|onepassword)* ]] && continue
        rm -f -- "$entry" && echo "Removed autostart entry ${entry:t}"
    done
}

# The 1Password app owns these settings and rewrites its settings file, so setup only
# reports the ones still off; the app is where they get turned on.
check_1password_settings() {
    local settings="$HOME/.config/1Password/settings/settings.json" missing=()
    if [ ! -f "$HOME/.config/autostart/com.onepassword.OnePassword.desktop" ]; then
        missing+=("Settings > General > Start at login")
    fi
    if ! jq -e '."sshAgent.enabled" == true' "$settings" &> /dev/null; then
        missing+=("Settings > Developer > Use the SSH agent")
    fi
    if ! jq -e '."developers.cliSharedLockState.enabled" == true' "$settings" &> /dev/null; then
        missing+=("Settings > Developer > Integrate with 1Password CLI")
    fi
    [ ${#missing[@]} -eq 0 ] && return 0
    echo "1Password: sign in to the app and turn on:"
    printf '  - %s\n' "${missing[@]}"
    echo "  then run gh-ssh-eduuh for the GitHub key, commit signing and the agent token (opa)."
}

# ~/.ssh/config is per machine (gh-ssh-eduuh writes it), so the shared settings live in
# config.d and are pulled in by an Include. It goes at the end behind `Match all`:
# gh-ssh-eduuh prepends a Host block, and an Include under a Host applies only to that host.
setup_ssh_multiplex() {
    local dotfiles_dir=~/projects/worktree/dotfiles/main
    [ -d "$dotfiles_dir" ] || dotfiles_dir=~/projects/dotfiles
    local cfg="$HOME/.ssh/config"

    mkdir -p "$HOME/.ssh/config.d" "$HOME/.ssh/cm" || return 1
    chmod 700 "$HOME/.ssh" "$HOME/.ssh/cm" || return 1
    _stow_with_backup "$dotfiles_dir/config/stow" ssh "ssh-multiplex" || return 1

    touch "$cfg" && chmod 600 "$cfg" || return 1
    grep -qxF 'Include config.d/*' "$cfg" && return 0
    printf '\nMatch all\nInclude config.d/*\n' >> "$cfg"
}

# One sudo approval (a 1Password prompt via bn-askpass) covers every terminal for an hour,
# rather than ~5 minutes in a single tty. visudo checks the file first: a broken sudoers
# file locks sudo out.
setup_sudo_timestamp() {
    local dest=/etc/sudoers.d/10-timestamp tmp
    tmp=$(mktemp) || return 1
    printf 'Defaults timestamp_type=global\nDefaults timestamp_timeout=60\n' > "$tmp"
    if sudo cmp -s "$tmp" "$dest"; then rm -f "$tmp"; return 0; fi
    # sudo: Debian keeps /usr/sbin off a user's PATH.
    if ! sudo visudo -cf "$tmp" > /dev/null; then
        rm -f "$tmp"; track_failure "sudo-timestamp" "visudo rejected $dest"; return 1
    fi
    sudo install -m 0440 -o 0 -g 0 "$tmp" "$dest"
    local rc=$?
    rm -f "$tmp"
    return $rc
}

# stow is all-or-nothing: one target that already exists as a real file aborts the
# entire tree. On a fresh machine that is routinely a stub some tool wrote before
# setup ran (Claude Code drops a {"theme":"dark"} ~/.claude/settings.json). Back the
# conflicting files up and retry once so the notes tree actually lands.
setup_personal_notes_stow() {
    local stow_dir=~/projects/personal-notes/stow

    if [ ! -d "$stow_dir" ]; then
        echo "personal-notes stow directory not found at $stow_dir — skipping."
        echo "ensure_personal_notes clones it; check the log above for a clone failure."
        return 0
    fi

    echo "Stowing personal-notes from $stow_dir..."
    _stow_with_backup "$stow_dir" home "personal-notes-stow"
}

setup_git_hooks() {
    echo "Setting up git hooks for all projects..."
    local hook_src_dir="$HOME/projects/worktree/dotfiles/main/.bin/git-hooks"
    [ -d "$hook_src_dir" ] || hook_src_dir="$HOME/projects/dotfiles/.bin/git-hooks"

    if [ ! -d "$hook_src_dir" ]; then
        track_failure "git-hooks" "Hook source dir not found at $hook_src_dir"
        return 0
    fi

    # Symlink every hook in .bin/git-hooks/ into a repo's hooks dir (pre-push,
    # pre-commit, …). Adding a new hook there needs no change here.
    _link_hooks() {
        local dest="$1" hook
        mkdir -p "$dest"
        for hook in "$hook_src_dir"/*(N.); do
            ln -sf "$hook" "$dest/${hook:t}" || track_failure "git-hooks" "Failed to link ${hook:t} into $dest"
        done
    }

    # Bare repos — hooks are shared across all their worktrees.
    local main installer
    for bare in ~/projects/bare/*.git(N/); do
        echo "Installing hooks in $(basename "$bare")..."
        _link_hooks "$bare/hooks"
        # A repo that ships its own hooks (homelab: backup + gitleaks) installs them over
        # the shared ones; its hook calls the shared one first, so nothing is lost.
        main=~/projects/worktree/${${bare:t}%.git}/main
        for installer in "$main"/install-hooks.sh(N.x) "$main"/*/install-hooks.sh(N.x); do
            echo "Running ${installer#$main/} in $(basename "$bare")..."
            "$installer" >/dev/null || track_failure "git-hooks" "$installer failed"
        done
    done

    # Regular clones (personal-notes). nvim and dotfiles are bare+worktree — their
    # hooks are installed by the ~/projects/bare/*.git loop above.
    for project in personal-notes; do
        local git_dir=~/projects/"$project"/.git
        if [ -d "$git_dir" ]; then
            echo "Installing hooks in $project..."
            _link_hooks "$git_dir/hooks"
        fi
    done
}

change_shell_to_zsh() {
    if [[ "$CODESPACES" == "true" ]]; then
        echo "Skipping shell change in Codespaces environment."
        return 0
    fi

    local zsh_path
    zsh_path=$(command -v zsh)

    if [[ "$SHELL" != "$zsh_path" ]]; then
        echo "Changing default shell to zsh ($zsh_path)..."

        # Handle platform-specific shell change commands
        case "$(detect_distro)" in
            darwin)
                # macOS doesn't need sudo for chsh
                if ! chsh -s "$zsh_path"; then
                    track_failure "shell" "Failed to change shell to zsh"
                fi
                ;;
            termux)
                # Termux has no sudo; chsh works directly
                if ! chsh -s "$zsh_path"; then
                    track_failure "shell" "Failed to change shell to zsh"
                fi
                ;;
            *)
                # Linux distributions typically need sudo
                if ! sudo chsh -s "$zsh_path" "$USER"; then
                    track_failure "shell" "Failed to change shell to zsh"
                fi
                ;;
        esac
    else
        echo "Shell is already set to zsh."
    fi
}
