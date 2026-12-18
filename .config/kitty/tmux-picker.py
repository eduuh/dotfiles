import concurrent.futures
import json
import os
from pathlib import Path
import re
import shutil
import shlex
import socket
import subprocess
import sys
import time


def cache_path():
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "kitty/tmux-hosts.json"


def cached_hosts(hosts):
    try:
        cache = cache_path()
        if not 0 <= time.time() - cache.stat().st_mtime < 60:
            return []
        saved = json.loads(cache.read_text())
        return [host for host in hosts if host in saved]
    except (OSError, ValueError, TypeError):
        return []


def refresh_hosts(hosts):
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        online = [host for host, ok in zip(hosts, pool.map(available, hosts)) if ok]
    cache = cache_path()
    temporary = cache.with_name(f"{cache.name}.{os.getpid()}")
    try:
        cache.parent.mkdir(parents=True, exist_ok=True)
        temporary.write_text(json.dumps(online))
        temporary.replace(cache)
    except OSError:
        pass
    finally:
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            pass
    return online


def mesh_hosts():
    config = Path.home() / ".ssh/config"
    if not config.exists():
        return []
    names = re.findall(
        r"^# >>> bn (?:tailnet|tunnel|mesh) ([a-zA-Z0-9][a-zA-Z0-9._-]*) >>>$",
        config.read_text(),
        re.MULTILINE,
    )
    local_names = {socket.gethostname().lower(), socket.gethostname().split(".")[0].lower()}
    return sorted({name for name in names if name.lower() not in local_names})


def available(host):
    try:
        result = subprocess.run(
            [
                "ssh", "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=2",
                "-o", "ConnectionAttempts=1", "-o", "StrictHostKeyChecking=yes",
                host, "true",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        return result.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def rows(hosts):
    rows = [f"local\tThis machine ({socket.gethostname().split('.')[0]})"]
    rows.extend(f"{host}\t{host} (SSH)" for host in hosts)
    return "\n".join(rows) + "\n"


def choose(hosts):
    if shutil.which("fzf"):
        refresh = shlex.join([sys.executable, str(Path(__file__).resolve()), "--list"])
        result = subprocess.run(
            [
                "fzf", "--no-multi", "--no-sort", "--layout=reverse", "--cycle",
                "--info=hidden", "--no-separator",
                "--delimiter=\t", "--with-nth=2..",
                "--prompt=tmux machine> ", "--header=Ctrl+T: next | Enter: connect | Esc: shell",
                "--bind=ctrl-t:down",
                f"--bind=load:unbind(load)+reload-sync({refresh})",
            ],
            input=rows(cached_hosts(hosts)),
            text=True,
            stdout=subprocess.PIPE,
            env={**os.environ, "FZF_DEFAULT_OPTS": "", "FZF_DEFAULT_OPTS_FILE": ""},
        )
        return result.stdout.partition("\t")[0].strip() if result.returncode == 0 else None
    options = rows(refresh_hosts(hosts)).splitlines()
    for index, row in enumerate(options, 1):
        print(f"{index}. {row.split(chr(9))[1]}")
    try:
        index = int(input("tmux machine (empty for shell): ")) - 1
        return options[index].split("\t")[0] if 0 <= index < len(options) else None
    except (ValueError, EOFError):
        return None


def shell():
    command = os.environ.get("SHELL") or "/bin/sh"
    os.execvp(command, [command, "-l"])


def local_session(workspace):
    lookup = (
        ["tmux", "list-sessions", "-F", "#{session_id}\t#{session_name}"]
        if workspace else ["tmux", "display-message", "-p", "#{session_id}"]
    )
    session = subprocess.run(
        lookup,
        text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    target = (
        next((line.partition("\t")[0] for line in session.stdout.splitlines()
              if line.partition("\t")[2] == "workspan"), None)
        if workspace else session.stdout.strip()
    )
    if session.returncode != 0 or not target:
        create = ["tmux", "new-session", "-d", "-P", "-F", "#{session_id}"]
        if workspace:
            create.extend(["-s", "workspan", "-n", "ssh-mode"])
        session = subprocess.run(create, text=True, stdout=subprocess.PIPE, check=True)
        target = session.stdout.strip()
    if workspace:
        windows = subprocess.check_output(
            ["tmux", "list-windows", "-t", target, "-F", "#{window_id}\t#{window_name}"],
            text=True,
        )
        window = next(
            (line.split("\t")[0] for line in windows.splitlines()
             if line.partition("\t")[2] == "ssh-mode"), None,
        )
        if window is None:
            window = subprocess.check_output(
                ["tmux", "new-window", "-d", "-P", "-F", "#{window_id}",
                 "-t", target, "-n", "ssh-mode"],
                text=True,
            ).strip()
        subprocess.run(["tmux", "select-window", "-t", window], check=True)
    return target


def main():
    # A new Kitty tab is a new client, not a nested tmux session.
    os.environ.pop("TMUX", None)
    os.environ.pop("TMUX_PANE", None)
    hosts = mesh_hosts() if shutil.which("workspan") else []
    if sys.argv[1:] == ["--list"]:
        print(rows(refresh_hosts(hosts)), end="")
        return
    workspace = sys.argv[1:] == ["--workspace"]
    host = "local" if workspace or sys.argv[1:] == ["--local"] else choose(hosts)
    if host == "local":
        if not shutil.which("tmux"):
            print("tmux is not installed; opening a shell.", file=sys.stderr)
            shell()
        target = local_session(workspace)
        right = subprocess.check_output(
            ["tmux", "show-options", "-Av", "-t", target, "status-right"], text=True
        ).rstrip("\n")
        for label in ("#h", "#H", "#{host}", "#{host_short}"):
            right = right.replace(label, "")
        left = subprocess.check_output(
            ["tmux", "show-options", "-Av", "-t", target, "status-left"], text=True
        ).rstrip("\n").replace("%H:%M", "").strip()
        format = subprocess.check_output(
            ["tmux", "show-options", "-Av", "-t", target, "status-format[0]"], text=True
        ).rstrip("\n").replace("%H:%M", "")
        right = right.replace("%H:%M", "")
        subprocess.run([
            "tmux", "set-option", "-t", target, "status", "on", ";",
            "set-option", "-t", target, "status-right", right, ";",
            "set-option", "-t", target, "status-left", left, ";",
            "set-option", "-t", target, "status-format[0]", format,
            ";", "set-option", "-t", target, "set-titles", "on",
            ";", "set-option", "-t", target, "set-titles-string",
            socket.gethostname().split(".")[0],
        ], check=True)
        subprocess.run([
            "tmux", "bind-key", "-n", "C-t", "display-popup", "-E",
            "-w", "65%", "-h", "40%",
            shlex.join([sys.executable, str(Path(__file__).resolve())]),
        ], check=True)
        command = ["tmux", "attach-session", "-t", target]
        os.execvp(command[0], command)
    elif host in hosts:
        command = [
            "ssh", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3", "-t", host,
            'export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$HOME/.bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; '
            'if command -v tmux >/dev/null 2>&1; then '
            'tmux new-session -Ad -s bn && tmux set-option -t bn status on '
            '&& tmux set-option -t bn status-right '
            '"$(tmux show-options -Av -t bn status-right '
            "| sed 's/#h//g; s/#H//g; s/#{host}//g; s/#{host_short}//g; s/%H:%M//g')\" "
            '&& tmux set-option -t bn status-left '
            '"$(tmux show-options -Av -t bn status-left | sed \'s/%H:%M//g; s/^ *//\')" '
            '&& tmux set-option -t bn "status-format[0]" '
            '"$(tmux show-options -Av -t bn "status-format[0]" | sed \'s/%H:%M//g\')" '
            '&& tmux set-option -t bn set-titles on '
            f"&& tmux set-option -t bn set-titles-string {shlex.quote(host)} "
            '&& exec tmux attach-session -t "=bn"; '
            'fi; exec "${SHELL:-/bin/sh}" -l',
        ]
        os.execvp(command[0], command)
    shell()


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError, KeyboardInterrupt) as error:
        print(f"\nKitty tmux picker: {error}", file=sys.stderr)
        shell()
