import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import shlex
import socket
import stat
import subprocess
import sys
from typing import NamedTuple
from uuid import uuid4


HOSTNAME = socket.gethostname().split(".")[0]
GUARD = Path(__file__).with_name("tmux-guard.conf")
SSH = [
    "ssh", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
    "-o", "ServerAliveCountMax=3",
]
REMOTE_PATH = 'export PATH="$HOME/.cargo/bin:$HOME/.local/bin:$HOME/.bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; '
# Sessions switched to after attach inherit the server's window-based title.
PICKER_TITLE = "#{?#{I/e:TMUX_PICKER_HOST},#{I/e:TMUX_PICKER_HOST}:#S,#{?#{I/e:KITTY_WINDOW_ID},#h:#S,#h:#W}}"


class Client(NamedTuple):
    tab: int
    control: list[str]
    match: str
    tty: str | None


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
    if not os.environ.get("KITTY_WINDOW_ID") or not shutil.which("kitten"):
        return
    own = os.environ.get("KITTY_LISTEN_ON", "")
    sockets = [own]
    if runtime := os.environ.get("XDG_RUNTIME_DIR"):
        for path in Path(runtime).glob("omarchy-kitty-*"):
            address = f"unix:{path}"
            try:
                info = path.lstat()
            except FileNotFoundError:
                continue
            if address != own and stat.S_ISSOCK(info.st_mode) and info.st_uid == os.getuid():
                sockets.append(address)
    for address in sockets:
        control = ["kitten", "@"]
        if address:
            control.extend(["--to", address])
        try:
            data = subprocess.check_output(
                [*control, "ls"], text=True, timeout=1, stderr=subprocess.DEVNULL,
            )
            groups = json.loads(data)
        except (OSError, subprocess.SubprocessError, ValueError):
            continue
        for group in groups:
            for tab, item in enumerate(group["tabs"], 1):
                for window in item["windows"]:
                    yield control, tab, window


def local_clients():
    if not shutil.which("tmux"):
        return {}
    result = subprocess.run([
        "tmux", "list-clients", "-F", "#{client_pid}\t#{client_tty}\t#{session_name}",
    ], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    clients = {}
    for line in result.stdout.splitlines():
        pid, tty, session = line.split("\t", 2)
        clients[int(pid)] = (tty, session)
    return clients


def kitty_sessions():
    local = local_clients()
    sessions = {}
    for control, tab, window in kitty_windows():
        pid = window["pid"]
        args = window["cmdline"]
        pids = [pid, *(p["pid"] for p in window["foreground_processes"])]
        client = next((p for p in pids if p in local), None)
        tty = None
        if client:
            tty, session = local[client]
            key = ("local", session)
        elif (len(args) >= 4 and Path(args[0]).name == "ssh" and args[-3] == "-t"
              and "tmux attach-session" in args[-1]):
            host = args[-2]
            prefix, _, session = window["title"].partition(":")
            if prefix != host or not session or not session.isprintable():
                continue
            key = (host, session)
        else:
            continue
        match = f"id:{window['id']} and pid:{pid}"
        sessions.setdefault(key, Client(tab, control, match, tty))
    return sessions


def act_on_client(client, detach=False):
    if detach and client.tty:
        # A manual attach may be running inside a shell; leave that shell alone.
        command = ["tmux", "detach-client", "-t", client.tty]
    else:
        action = "close-window" if detach else "focus-window"
        command = [*client.control, action, "--match", client.match]
    return subprocess.run(command).returncode == 0


def choose(options, can_detach=False, machine=None):
    prompt = f"{machine} session" if machine else "tmux machine"
    if shutil.which("fzf"):
        header = "Ctrl+T: next | Enter: connect | Esc: shell"
        if machine:
            header = "Ctrl+T: next | Enter: select | Esc: back"
        elif can_detach:
            header = "Ctrl+T: next | Enter: focus/connect | Ctrl+X: detach | Esc: shell"
        result = subprocess.run(
            [
                "fzf", "--no-multi", "--no-sort", "--layout=reverse", "--cycle",
                "--info=hidden", "--no-separator",
                "--delimiter=\t", "--with-nth=2..",
                f"--prompt={prompt}> ", f"--header={header}",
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
        index = int(input(f"{prompt}: ")) - 1
        return (index if 0 <= index < len(options) else None), False
    except (ValueError, EOFError):
        return None, False


def picker_options(hosts, sessions):
    options = {}
    for host in ["local", *hosts]:
        name = HOSTNAME if host == "local" else host
        for (machine, session), client in sessions.items():
            if machine == host:
                options[host, session] = f"{name}:{session} (open, tab {client.tab})"
        options[host, None] = f"This machine ({name})" if host == "local" else f"{name} (SSH)"
    return options


def choose_session(host):
    if host == "local" and not shutil.which("tmux"):
        return None, None
    command = ["tmux", "list-sessions", "-F", "#{session_id}\t#{session_name}"]
    if host != "local":
        query = REMOTE_PATH + "command -v tmux >/dev/null || exit 127; "
        command = [*SSH, host, query + shlex.join(command) + " 2>/dev/null || :"]
    result = subprocess.run(command, text=True, stdout=subprocess.PIPE)
    if host != "local" and result.returncode:
        if result.returncode == 127:
            return None, None
        raise subprocess.CalledProcessError(result.returncode, command)
    sessions = {}
    for line in result.stdout.splitlines():
        ident, _, name = line.partition("\t")
        if re.fullmatch(r"\$\d+", ident) and name.isprintable() and name:
            sessions[name] = ident
    machine = HOSTNAME if host == "local" else host
    index, _ = choose([*sessions, "+ New session"], machine=machine)
    if index is None:
        return None
    if index < len(sessions):
        name = list(sessions)[index]
    else:
        while True:
            name = input("New session name (empty to go back): ").strip()
            if not name:
                return None
            if not name.isdigit() and re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]*", name):
                break
            print("Use letters, numbers, _ or -; no leading - or all-numeric names.")
    return name, sessions.get(name)


def pick_machine(hosts, kitty):
    while True:
        sessions = kitty_sessions() if kitty else {}
        options = picker_options(hosts, sessions)
        index, detach = choose(options.values(), bool(sessions))
        if index is None:
            return None, None, None
        host, name = list(options)[index]
        if not kitty:
            return host, None, None
        if name is not None:
            client = sessions[host, name]
            if kitty_sessions().get((host, name)) != client:
                continue
            if act_on_client(client, detach) and not detach:
                sys.exit(0)
            continue
        if detach:
            continue
        selected = choose_session(host)
        if selected is None:
            continue
        name, ident = selected
        client = kitty_sessions().get((host, name))
        if not client:
            return host, name, ident
        if act_on_client(client):
            sys.exit(0)


def shell():
    command = os.environ.get("SHELL") or "/bin/sh"
    os.execvp(command, [command, "-l"])


def local_session(workspace, name=None, ident=None):
    if ident:
        return ident
    if name:
        return subprocess.check_output([
            "tmux", "new-session", "-d", "-P", "-F", "#{session_id}", "-s", name,
        ], text=True).strip()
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


def kitty_origin():
    # The same user can have several computers with the same hostname.
    directory = Path.home() / ".local/state/kitty"
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / "tmux-origin").open("a+") as state:
        fcntl.flock(state, fcntl.LOCK_EX)
        state.seek(0)
        origin = state.read().strip()
        if not origin:
            origin = uuid4().hex
            state.write(origin)
        return origin


def remote_command(host, name, ident, kitty):
    if ident:
        setup = f"target={shlex.quote(ident)}"
    elif name:
        setup = f'target=$(tmux new-session -dP -F "#{{session_id}}" -s {shlex.quote(name)})'
    else:
        setup = '{ tmux has-session -t "=bn" 2>/dev/null || tmux new-session -d -s bn; } && target="=bn:"'
    if kitty:
        setup += (
            f" && export TMUX_PICKER_ORIGIN={shlex.quote(kitty_origin())}"
            f" && printf %s {shlex.quote(GUARD.read_text())} | tmux source-file -"
        )
    return (
        REMOTE_PATH
        + 'if command -v tmux >/dev/null 2>&1; then '
        + setup
        + ' && tmux set-option -t "$target" status on '
        '&& tmux set-option -t "$target" status-right '
        '"$(tmux show-options -Av -t "$target" status-right '
        "| sed 's/#h//g; s/#H//g; s/#{host}//g; s/#{host_short}//g; s/%H:%M//g')\" "
        '&& tmux set-option -t "$target" status-left '
        '"$(tmux show-options -Av -t "$target" status-left | sed \'s/%H:%M//g; s/^ *//\')" '
        '&& tmux set-option -t "$target" "status-format[0]" '
        '"$(tmux show-options -Av -t "$target" "status-format[0]" | sed \'s/%H:%M//g\')" '
        '&& tmux set-option -t "$target" set-titles on '
        f'&& tmux set-option -t "$target" set-titles-string {shlex.quote(PICKER_TITLE)} '
        '&& { if [ "$(tmux show-options -gv set-titles-string)" = "#h:#W" ]; then '
        f'tmux set-option -g set-titles-string {shlex.quote(PICKER_TITLE)}; fi; }} '
        f'&& export TMUX_PICKER_HOST={shlex.quote(host)} '
        '&& exec tmux attach-session -t "$target"; '
        'fi; exec "${SHELL:-/bin/sh}" -l'
    )


def main():
    # A new Kitty tab is a new client, not a nested tmux session.
    os.environ.pop("TMUX", None)
    os.environ.pop("TMUX_PANE", None)
    hosts = mesh_hosts()
    workspace = "--workspace" in sys.argv[1:]
    kitty = "--kitty" in sys.argv[1:]
    if workspace or sys.argv[1:] == ["--local"]:
        host, name, ident = "local", None, None
        if kitty:
            client = kitty_sessions().get(("local", "workspan"))
            if client and act_on_client(client):
                return
    else:
        host, name, ident = pick_machine(hosts, kitty)
    if host == "local":
        if not shutil.which("tmux"):
            print("tmux is not installed; opening a shell.", file=sys.stderr)
            shell()
        target = local_session(workspace, name, ident)
        if kitty:
            subprocess.run(["tmux", "source-file", str(GUARD)], check=True)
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
            PICKER_TITLE,
        ], check=True)
        subprocess.run([
            "tmux", "bind-key", "-n", "C-t", "display-popup", "-E",
            "-w", "65%", "-h", "40%",
            shlex.join([sys.executable, str(Path(__file__).resolve())]),
        ], check=True)
        command = ["tmux", "attach-session", "-t", target]
        os.execvp(command[0], command)
    elif host in hosts:
        command = [*SSH, "-t", host, remote_command(host, name, ident, kitty)]
        os.execvp(command[0], command)
    shell()


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError, KeyboardInterrupt, EOFError) as error:
        print(f"\nKitty tmux picker: {error}", file=sys.stderr)
        shell()
