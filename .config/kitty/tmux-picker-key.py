from pathlib import Path

from kittens.tui.handler import result_handler


def main(args):
    pass


@result_handler(no_ui=True)
def handle_result(args, answer, target_window_id, boss):
    if args[1:] == ["--install-focus"]:
        from kitty.launch import load_watch_modules

        watchers = load_watch_modules(["tmux-focus.py"])
        if watchers:
            for window in boss.all_windows:
                window.watchers.add(watchers)
        return
    manager = boss.active_tab_manager
    if manager is None:
        return
    for tab in manager.tabs:
        for window in tab.windows:
            processes = window.child.foreground_processes
            if any(
                any(Path(arg).name == "tmux-picker.py" for arg in process["cmdline"])
                for process in processes
            ):
                manager.set_active_tab(tab)
                boss.call_remote_control(window, (
                    "send-key", "--match", f"id:{window.id}", "down",
                ))
                return
    window = boss.window_id_map.get(target_window_id)
    boss.call_remote_control(window, (
        "launch", "--type=tab",
        "python3", str(Path.home() / ".config/kitty/tmux-picker.py"), "--kitty",
    ))
