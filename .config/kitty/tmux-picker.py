import concurrent.futures
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys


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


def choose(hosts):
    rows = [f"local\tThis machine ({socket.gethostname().split('.')[0]})"]
    rows.extend(f"{host}\t{host} (SSH)" for host in hosts)
    if shutil.which("fzf"):
        result = subprocess.run(
            [
                "fzf", "--no-multi", "--no-sort", "--layout=reverse",
                "--delimiter=\t", "--with-nth=2..",
                "--prompt=tmux machine> ", "--header=Enter: connect | Esc: shell",
            ],
            input="\n".join(rows) + "\n",
            text=True,
            stdout=subprocess.PIPE,
            env={**os.environ, "FZF_DEFAULT_OPTS": "", "FZF_DEFAULT_OPTS_FILE": ""},
        )
        return result.stdout.split("\t")[0] if result.returncode == 0 else None
    for index, row in enumerate(rows, 1):
        print(f"{index}. {row.split(chr(9))[1]}")
    try:
        index = int(input("tmux machine (empty for shell): ")) - 1
        return rows[index].split("\t")[0] if 0 <= index < len(rows) else None
    except (ValueError, EOFError):
        return None


def shell():
    command = os.environ.get("SHELL") or "/bin/sh"
    os.execvp(command, [command, "-l"])


def main():
    # A new Kitty tab is a new client, not a nested tmux session.
    os.environ.pop("TMUX", None)
    os.environ.pop("TMUX_PANE", None)
    hosts = mesh_hosts() if shutil.which("workspan") else []
    if hosts:
        print("Finding available mesh machines...", flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            hosts = [host for host, online in zip(hosts, pool.map(available, hosts)) if online]
    host = choose(hosts)
    if host == "local":
        if not shutil.which("tmux"):
            print("tmux is not installed; opening a shell.", file=sys.stderr)
            shell()
        exists = subprocess.run(
            ["tmux", "has-session"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        ).returncode == 0
        command = ["tmux", "attach-session"] if exists else ["tmux", "new-session"]
        os.execvp(command[0], command)
    elif host in hosts:
        os.execvp("workspan", ["workspan", "machine", "connect", host])
    shell()


if __name__ == "__main__":
    try:
        main()
    except (OSError, KeyboardInterrupt) as error:
        print(f"\nKitty tmux picker: {error}", file=sys.stderr)
        shell()
