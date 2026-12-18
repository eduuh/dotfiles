# Ubuntu's /etc/zsh/zshrc runs a FULL `compinit` on every interactive shell —
# ~330ms, before any of our config, and entirely wasted because .zshrc runs its
# own cached `compinit -C` a moment later. The file documents this flag itself:
#   "If you don't want compinit called here, place the line
#    skip_global_compinit=1 in your $ZDOTDIR/.zshenv"
# .zshenv is read before /etc/zsh/zshrc, which is what makes this work here.
# Measured: an empty interactive shell went from ~400ms to ~60ms.
skip_global_compinit=1

[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

# A command run over ssh (Tailscale SSH runs `zsh -c`) reads only this file, so it gets no
# locale; tmux then treats the attaching client as non-UTF-8 and draws every icon as `_`.
if [ -z "${LC_ALL:-}${LC_CTYPE:-}${LANG:-}" ]; then
  [ -r /etc/locale.conf ] && LANG=$(. /etc/locale.conf; printf %s "${LANG:-}")
  export LANG="${LANG:-C.UTF-8}"
fi

# User-local tools on PATH for ALL shells, not just interactive ones: workspan + its workflow
# scripts and fzf/zoxide/nvim live in ~/.local/bin, legacy helpers in ~/.bin.
# Keeping this in .zshenv (not .zshrc) lets non-interactive `zsh -c` — e.g. tmux popups —
# resolve them without paying the full interactive-shell startup cost.
export PATH="$HOME/.bin:$HOME/.local/bin:$PATH"

# SSH keys live in 1Password; its agent signs for them after an approval in the app. Set
# for all shells so ssh, git and agents' tool calls reach it. A shell that came in over
# ssh keeps its forwarded agent instead.
if [ -z "${SSH_CONNECTION:-}" ] || [ -z "${SSH_AUTH_SOCK:-}" ]; then
  for _op_sock in "$HOME/.1password/agent.sock" \
      "$HOME/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"; do
    [ -S "$_op_sock" ] && { export SSH_AUTH_SOCK="$_op_sock"; break; }
  done
  unset _op_sock
fi

# node, for the same reason and by the same rule. nvm only puts node on PATH for
# shells that source nvm.sh, which non-interactive ones don't — so `zsh -c 'node -v'`
# failed, and every cron job, build script and tmux popup needing node had to source
# nvm.sh itself. That is why build.sh carries an nvm block, and why the notes say to
# `source ~/.nvm/nvm.sh` in non-login shells.
#
# Resolving the default version costs a couple of file reads and a directory test —
# cheap enough for a file that runs on EVERY zsh, including scripts. The nvm function
# itself stays out of here; .zshrc loads it on demand for shells that switch
# versions. This only guarantees a node exists.
#
# The alias is frequently NOT a version. `nvm install --lts` — which is exactly what
# setup runs — writes `lts/*` into alias/default, which points at alias/lts/*, which
# points at alias/lts/<codename>, which finally holds the version. Following only the
# first hop left node off PATH entirely on a fresh Linux box: bn's installer reported
# "npx not found", and any MCP server spawned as `npx …` could not start. macOS never
# showed it because node there comes from Homebrew, not nvm.
if [ -z "${NVM_BIN:-}" ] && [ -r "$HOME/.nvm/alias/default" ]; then
  _node_alias=$(<"$HOME/.nvm/alias/default")
  # Bounded: an alias loop must not hang every shell this file runs in.
  _node_hops=0
  while [ -n "$_node_alias" ] && [ "$_node_hops" -lt 5 ]; do
    _node_bin=""
    # The alias may hold a bare version (22.18.0) or a v-prefixed one.
    for _node_try in "$_node_alias" "v$_node_alias"; do
      [ -d "$HOME/.nvm/versions/node/$_node_try/bin" ] && { _node_bin="$HOME/.nvm/versions/node/$_node_try/bin"; break; }
    done
    [ -n "$_node_bin" ] && break
    # Not a version, so it names another alias — follow it.
    [ -r "$HOME/.nvm/alias/$_node_alias" ] || { _node_alias=""; break; }
    _node_alias=$(<"$HOME/.nvm/alias/$_node_alias")
    _node_hops=$((_node_hops + 1))
  done

  # Alias missing, broken, or pointing at a version that is not installed: fall back
  # to the newest installed one, so "node exists" does not hinge on alias bookkeeping.
  if [ -z "$_node_bin" ]; then
    for _node_try in "$HOME"/.nvm/versions/node/*/bin(NnOn); do
      _node_bin="$_node_try"
      break
    done
  fi

  [ -n "$_node_bin" ] && export PATH="$_node_bin:$PATH"
  unset _node_alias _node_hops _node_bin _node_try
fi

# Lives in .zshenv, not .zshrc: cargo fingerprints RUSTFLAGS, so a value only interactive
# shells set made every agent/tmux-popup build rebuild from scratch. Guarded because a nested
# zsh inherits the export and appending again changes the fingerprint too.
# Rust build cache (added by copilot: cut rebuild time).
# mold: much faster linker on every build/link (helps all worktrees + the
# edit->test loop). sccache: caches dependency compilation, so clean rebuilds
# and target-wipe/CI-path rebuilds are ~8x faster (cross-worktree hits are
# limited: sccache's Rust key includes dep paths, so a fresh worktree misses).
# Guarded so these only activate where the tools are installed (portable no-op).
if command -v sccache >/dev/null 2>&1; then
  export RUSTC_WRAPPER=sccache
  export SCCACHE_CACHE_SIZE=20G     # deps are large; default 10G evicts too often
  # NB: leave CARGO_INCREMENTAL at default. cargo builds registry deps
  # non-incrementally (so sccache caches them on clean/CI-path rebuilds),
  # while your workspace crates keep fast incremental edits (sccache passes
  # those through uncached). Forcing =0 would cache your crates too but slow
  # the everyday edit->test loop, so we don't.
fi
if command -v mold >/dev/null 2>&1; then
  [[ $RUSTFLAGS == *fuse-ld=mold* ]] || export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C link-arg=-fuse-ld=mold"
fi

# Drop duplicate PATH/fpath entries (first occurrence wins). Run last: -U only dedupes when it
# is applied or on array (path=) edits; `export PATH=...` scalar assignments bypass it.
typeset -U path fpath
