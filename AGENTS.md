# Agent instructions for this repo

## Always run the config after changing it

A change to this repo isn't done until it has been applied on this machine and the new
behavior has been seen working. A syntax check or a passing unit of shell isn't enough:
setup has steps that skip, files that stow into `$HOME`, and tools that only exist once
installed.

1. **Before merging, test the piece you changed** from your worktree. Source
   `.bin/setup/common.sh` and call the function you changed. If it writes into `$HOME`,
   point `HOME` at a scratch directory so a broken version can't damage the real one.
2. **After merging, run the real setup.** Fast-forward the `main` worktree (setup stows
   from it), then run `./setup.sh` there. It's long, so run it in a tmux pane with
   `workspan cmd run -- ./setup.sh` and wait on it in the background.
3. **Check the result itself, not just the exit code.** Confirm the thing that was asked
   for: the tool runs (`yq --version`), the setting is in effect, the window is gone.
4. **If it fails, the task isn't finished.** Fix it, run setup again, and repeat until it
   works. Report the failure and the fix; never report success from a run you didn't see
   pass.

## Setup pitfalls

- `step <name> …` in `setup.sh` records a marker and **skips forever after** its first
  success. New work added inside an existing `step` never reaches machines that already
  ran setup. Give it its own step (a new name runs once everywhere) or use
  `step_always` when it must re-apply every run.
- Everything at the repo root is stowed into `$HOME`. A new root file becomes
  `~/<file>` unless `setup_symlinks` ignores it; this file and `CLAUDE.md` are ignored
  there for that reason.
