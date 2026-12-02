#!/usr/bin/env bash
# reset.sh — remove my data and credentials from this Linux machine.
#
# The reverse of bootstrap/prep/setup: it deletes ~/projects (every repo), the $HOME
# symlinks stowed from it, workspan state and its user timers, keys and logins (ssh, gpg,
# gh, cloud CLIs, agents), browser and mail profiles, shell history and the XDG user
# folders. The OS, installed packages and system services are left alone.
#
#   ./reset.sh                 dry run: check for unpushed work, list what would go
#   ./reset.sh --yes           do it (asks you to type the hostname first)
#   ./reset.sh --yes --force   do it even if some work is not pushed
#   --keep-github-key          don't delete this machine's SSH key from GitHub
#
# Linux only. Run it as yourself, not root.
set -uo pipefail

YES=false FORCE=false REVOKE_KEY=true
for a in "$@"; do
    case "$a" in
        --yes) YES=true ;;
        --force) FORCE=true ;;
        --keep-github-key) REVOKE_KEY=false ;;
        -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "unknown option: $a" >&2; exit 2 ;;
    esac
done

[[ "$(uname -s)" == Linux ]] || { echo "reset.sh supports Linux only." >&2; exit 1; }
[[ "$(id -u)" != 0 ]] || { echo "Run reset.sh as your user, not root." >&2; exit 1; }
[[ -n "${HOME:-}" && "$HOME" != / && -d "$HOME" ]] || { echo "HOME is not sane: '${HOME:-}'" >&2; exit 1; }

# This script lives inside ~/projects, which it deletes. Bash reads a script as it
# runs, so carry on from a copy outside the tree.
if [[ -z "${RESET_FROM_COPY:-}" ]]; then
    copy=$(mktemp /tmp/reset.XXXXXX.sh) && cp "$0" "$copy" && chmod +x "$copy"
    RESET_FROM_COPY=1 exec bash "$copy" "$@"
fi
trap 'rm -f "$0"' EXIT

PROJECTS="$HOME/projects"

# Everything removed, relative to $HOME. Only paths that exist are shown or touched.
TARGETS=(
    projects
    .local/state/dotfiles .config/bn .bn .local/share/workspan .cache/workspan
    .ssh .gnupg .git-credentials .config/gh .password-store .local/share/keyrings
    .config/op .config/1Password .config/sops .kube .talos .docker .azure .aws
    .config/gcloud .wrangler .cloudflared .npmrc .pypirc .cargo/credentials.toml
    .claude .claude.json .claude.json.backup .copilot .config/github-copilot
    .mozilla .thunderbird .config/BraveSoftware .config/google-chrome .config/chromium
    .config/net.imput.helium .config/Slack .config/discord
    .local/state/zsh .zsh_history .bash_history .python_history .node_repl_history .lesshst .viminfo
    .local/share/zoxide .local/share/atuin .local/share/nvim .local/state/nvim
    .local/share/recently-used.xbel .cache
    Documents Downloads Pictures Videos Music Desktop Templates Public
)

say() { printf '%s\n' "$@"; }
hr()  { printf '\n== %s\n' "$*"; }

# --- 1. unpushed work ----------------------------------------------------------
# Every repo under ~/projects: branches not on any remote (unless a merged PR covers
# them, as squash merges leave the branch's own commits off the remote), stashes and
# dirty worktrees. Workspan's live state in branch-notes is rewritten every few
# minutes and synced by its own timer, so changes under */state/ there don't count.
merged_pr() {  # repo branch -> true when GitHub has a merged PR from that branch
    command -v gh >/dev/null || return 1
    local slug
    slug=$(git -C "$1" remote get-url origin 2>/dev/null | sed -E 's#^[^:]+:##; s#^.*github\.com/##; s#\.git$##')
    [[ -n "$slug" ]] || return 1
    [[ -n "$(gh pr list --repo "$slug" --head "$2" --state merged --json number -q '.[0].number' 2>/dev/null)" ]]
}

scan_repo() {
    local r=$1 br up track n wt dirty
    git -C "$r" fetch --all --quiet 2>/dev/null
    while IFS='|' read -r br up track; do
        n=$(git -C "$r" rev-list --count "refs/heads/$br" --not --remotes 2>/dev/null || echo 0)
        [[ "$n" == 0 ]] && continue
        if [[ -n "$up" && "$track" != "[gone]" ]]; then
            [[ "$track" == *ahead* ]] && say "  $r: branch $br $track vs $up"
        elif ! merged_pr "$r" "$br"; then
            say "  $r: branch $br has $n commit(s) on no remote"
        fi
    done < <(git -C "$r" for-each-ref --format='%(refname:short)|%(upstream:short)|%(upstream:track)' refs/heads)

    n=$(git -C "$r" stash list 2>/dev/null | wc -l)
    [[ "$n" != 0 ]] && say "  $r: $n stash(es)"

    while IFS= read -r wt; do
        [[ -d "$wt" ]] || continue
        dirty=$(git -C "$wt" status --porcelain 2>/dev/null)
        [[ "$wt" == "$PROJECTS/branch-notes" ]] && dirty=$(grep -v '/state/' <<<"$dirty")
        [[ -n "$dirty" ]] && say "  $wt: $(wc -l <<<"$dirty") uncommitted file(s)"
    done < <(git -C "$r" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
}

hr "Checking $PROJECTS for unpushed work"
findings=""
if [[ -d "$PROJECTS" ]]; then
    while IFS= read -r r; do
        findings+=$(scan_repo "$r")$'\n'
    done < <({ ls -d "$PROJECTS"/bare/*.git 2>/dev/null
               find "$PROJECTS" -maxdepth 3 -name .git -type d -not -path '*/bare/*' -printf '%h\n'; } | sort -u)
fi
findings=$(sed '/^$/d' <<<"$findings")
if [[ -n "$findings" ]]; then
    say "$findings"
    if [[ "$FORCE" != true ]]; then
        say "" "Push or discard that first, or re-run with --force to delete it anyway."
        exit 1
    fi
    say "--force: deleting it anyway."
else
    say "  nothing unpushed."
fi

# --- 2. what would go ----------------------------------------------------------
existing=()
for t in "${TARGETS[@]}"; do [[ -e "$HOME/$t" || -L "$HOME/$t" ]] && existing+=("$t"); done
mapfile -t links < <(find "$HOME" -maxdepth 4 -path "$PROJECTS" -prune -o -type l -lname "*projects/*" -print 2>/dev/null)
mapfile -t units < <(ls "$HOME"/.config/systemd/user/bn-*.{service,timer} 2>/dev/null)
mapfile -t bak < <(find "$HOME" -maxdepth 3 -path "$PROJECTS" -prune -o -name '*.bak-*' -print 2>/dev/null)

hr "Will remove"
for t in "${existing[@]}"; do say "  ~/$t  ($(du -sh "$HOME/$t" 2>/dev/null | cut -f1))"; done
say "  ${#links[@]} symlink(s) into ~/projects (stowed dotfiles)"
say "  ${#units[@]} workspan systemd user unit(s)"
say "  ${#bak[@]} stow/setup backup file(s) (*.bak-*)"
command -v gh >/dev/null && gh auth status >/dev/null 2>&1 && {
    say "  GitHub CLI logins (gh auth logout)"
    [[ "$REVOKE_KEY" == true ]] && say "  this machine's SSH keys on GitHub (keys whose private file is in ~/.ssh)"
}

if [[ "$YES" != true ]]; then
    say "" "Dry run — nothing deleted. Re-run with --yes to do it."
    exit 0
fi

# --- 3. do it --------------------------------------------------------------------
host=$(hostname)
printf '\nThis deletes the above on %s and cannot be undone.\nType the hostname to continue: ' "$host"
read -r answer
[[ "$answer" == "$host" ]] || { say "Hostname didn't match — nothing deleted."; exit 1; }

hr "Stopping workspan"
systemctl --user stop 'bn-*.timer' 'bn-*.service' 2>/dev/null
for u in "${units[@]}"; do systemctl --user disable "$(basename "$u")" >/dev/null 2>&1; rm -f "$u"; done
systemctl --user daemon-reload 2>/dev/null
pkill -u "$USER" -x workspan 2>/dev/null

if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    hr "GitHub"
    if [[ "$REVOKE_KEY" == true ]]; then
        # Keys GitHub knows whose private half is stored on this machine. A lone .pub
        # is a vault key served by the 1Password agent (gh-ssh-eduuh writes it so ssh
        # can pick the identity); every machine shares it, so it is never revoked here.
        for pub in "$HOME"/.ssh/*.pub; do
            [[ -f "$pub" && -f "${pub%.pub}" ]] || continue
            key=$(awk '{print $2}' "$pub")
            gh api user/keys --paginate -q ".[] | select(.key | contains(\"$key\")) | .id" 2>/dev/null |
                while read -r id; do
                    gh api -X DELETE "user/keys/$id" && say "  removed GitHub SSH key $id ($(basename "$pub"))"
                done
        done
    fi
    for u in $(gh auth status 2>&1 | sed -nE 's/.*account ([^ ]+).*/\1/p' | sort -u); do
        gh auth logout --hostname github.com --user "$u" >/dev/null 2>&1 && say "  logged out $u"
    done
fi

hr "Deleting"
for l in "${links[@]}"; do rm -f "$l"; done
say "  removed ${#links[@]} symlink(s)"
for b in "${bak[@]}"; do rm -rf "$b"; done
for t in "${existing[@]}"; do
    chmod -R u+w "$HOME/$t" 2>/dev/null   # go module caches are read-only
    rm -rf "${HOME:?}/$t" && say "  removed ~/$t"
done

hr "Done"
say "Your data is gone from $host. Still here: the OS, installed packages, system"
say "services (keyflow, tailscale), and your shell (zsh). Log out to end this session."
