def on_set_user_var(boss, window, data):
    if data["key"] == "tmux_picker_focus" and data["value"] == "1":
        boss.set_active_window(window, switch_os_window_if_needed=True)
