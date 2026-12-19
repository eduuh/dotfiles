import json
import os
from pathlib import Path
import re
import shutil
import shlex
import socket
import subprocess
import sys


HOSTNAME = socket.gethostname().split(".")[0]
# Sessions switched to after attach inherit the server's window-based title.
PICKER_TITLE = "#{?#{I/e:TMUX_PICKER_HOST},#{I/e:TMUX_PICKER_HOST}:#S,#h:#W}"


def mesh_hosts():
    config = Path.home() / ".ssh/config"
    if not config.exists():
        return []
    names = re.findall(
        r"^# >>> bn (?:tailnet|tunnel|mesh) ([a-zA-Z0-9][a-zA-Z0-9._-]*) >>>$",
        config.read_text(),
        re.MULTILINE,
    )
    local_names = {socket.gethostname().lower(), HOSTNAME.lower()}
    return sorted({name for name in names if name.lower() not in local_names})


def kitty_windows():
    picker = os.environ.get("KITTY_WINDOW_ID")
    if not picker or not shutil.which("kitten"):
        return []
    try:
        data = subprocess.check_output(
            ["kitten", "@", "ls"], text=True, timeout=1, stderr=subprocess.DEVNULL,
        )
        for group in json.loads(data):
            windows = [(index, w) for index, tab in enumerate(group["tabs"], 1) for w in tab["windows"]]
            if any(str(w["id"]) == picker for _, w in windows):
                return windows
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    return []


def local_clients():
    if not shutil.which("tmux"):
        return {}, None
    result = subprocess.run([
        "tmux", "list-clients", "-F", "#{client_pid}\t#{session_name}",
        ";", "display-message", "-p", "#{session_name}",
    ], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    lines = result.stdout.splitlines()
    if result.returncode or not lines:
        return {}, None
    current = lines.pop()
    return dict(line.split("\t", 1) for line in lines), current


def kitty_sessions():
    local, current = local_clients()
    sessions = {}
    for tab, window in kitty_windows():
        pid = window["pid"]
        args = window["cmdline"]
        if str(pid) in local:
            key = ("local", local[str(pid)])
        elif (len(args) >= 4 and Path(args[0]).name == "ssh" and args[-3] == "-t"
              and "tmux attach-session" in args[-1]):
            host = args[-2]
            prefix, _, session = window["title"].partition(":")
            if prefix != host or not session or not session.isprintable():
                continue
            key = (host, session)
        else:
            continue
        sessions[key] = tab, f"id:{window['id']} and pid:{pid}"
    return sessions, current


def choose(options, can_detach):
    if shutil.which("fzf"):
        header = "Ctrl+T: next | Enter: connect | Esc: shell"
        if can_detach:
            header = "Ctrl+T: next | Enter: focus/connect | Ctrl+X: detach | Esc: shell"
        result = subprocess.run(
            [
                "fzf", "--no-multi", "--no-sort", "--layout=reverse", "--cycle",
                "--info=hidden", "--no-separator",
                "--delimiter=\t", "--with-nth=2..",
                "--prompt=tmux machine> ", f"--header={header}",
                *(["--expect=ctrl-x"] if can_detach else []),
                "--bind=ctrl-t:down",
            ],
            input="".join(f"{index}\t{label}\n" for index, label in enumerate(options)),
            text=True,
            stdout=subprocess.PIPE,
            env={**os.environ, "FZF_DEFAULT_OPTS": "", "FZF_DEFAULT_OPTS_FILE": ""},
        )
        if result.returncode:
            return None, False
        lines = result.stdout.splitlines()
        if not lines or (can_detach and len(lines) < 2):
            return None, False
        return int(lines[-1].partition("\t")[0]), lines[0] == "ctrl-x"
    for index, label in enumerate(options, 1):
        print(f"{index}. {label}")
    try:
        index = int(input("tmux machine (empty for shell): ")) - 1
        return (index if 0 <= index < len(options) else None), False
    except (ValueError, EOFError):
        return None, False


def picker_options(hosts, sessions, current):
    options = {}
    for host in ["local", *hosts]:
        name = HOSTNAME if host == "local" else host
        default = current if host == "local" else "bn"
        for (machine, session), (tab, _) in sessions.items():
            if machine == host:
                options[host, session] = f"{name}:{session} (open, tab {tab})"
        if (host, default) not in sessions:
            label = f"This machine ({name})" if host == "local" else f"{name} (SSH)"
            options[host, default] = label
    return options


def pick_machine(hosts, kitty):
    while True:
        sessions, current = kitty_sessions() if kitty else ({}, None)
        options = picker_options(hosts, sessions, current)
        index, detach = choose(options.values(), bool(sessions))
        if index is None:
            return None
        target = list(options)[index]
        client = sessions.get(target)
        if detach and not client:
            continue
        if kitty:
            live, current = kitty_sessions()
            if live.get(target) != client:
                continue
            if not client and target[0] == "local" and target[1] != current:
                continue
        if not client:
            return target[0]
        _, match = client
        action = "close-window" if detach else "focus-window"
        result = subprocess.run(["kitten", "@", action, "--match", match])
        if not detach and result.returncode == 0:
            sys.exit(0)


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
    hosts = mesh_hosts()
    workspace = sys.argv[1:] == ["--workspace"]
    local = workspace or sys.argv[1:] == ["--local"]
    host = "local" if local else pick_machine(hosts, sys.argv[1:] == ["--kitty"])
    if host == "local":
        if not shutil.which("tmux"):
            print("tmux is not installed; opening a shell.", file=sys.stderr)
            shell()
        target = local_session(workspace)
        os.environ["TMUX_PICKER_HOST"] = HOSTNAME
        title = subprocess.check_output(
            ["tmux", "show-options", "-gv", "set-titles-string"], text=True
        ).strip()
        if title == "#h:#W":
            subprocess.run(["tmux", "set-option", "-g", "set-titles-string", PICKER_TITLE], check=True)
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
            f"{HOSTNAME}:#S",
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
            f"&& tmux set-option -t bn set-titles-string {shlex.quote(host + ':#S')} "
            '&& { if [ "$(tmux show-options -gv set-titles-string)" = "#h:#W" ]; then '
            f'tmux set-option -g set-titles-string {shlex.quote(PICKER_TITLE)}; fi; }} '
            f'&& export TMUX_PICKER_HOST={shlex.quote(host)} '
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
