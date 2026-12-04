"""Expose the local endpoint during Windows packaged-app activation only."""

import os
import sys
import winreg


def main() -> None:
    name = "CODEX_APP_SERVER_WS_URL"
    url = os.environ[name]
    with winreg.OpenKey(
        winreg.HKEY_CURRENT_USER, "Volatile Environment", 0,
        winreg.KEY_QUERY_VALUE | winreg.KEY_SET_VALUE,
    ) as key:
        try:
            previous = winreg.QueryValueEx(key, name)
        except FileNotFoundError:
            previous = None
        try:
            winreg.SetValueEx(key, name, 0, winreg.REG_SZ, url)
            print("ready", flush=True)
            # The launcher closes this pipe after the real Desktop connects.
            # Windows also closes it if the launcher is terminated.
            sys.stdin.buffer.read(1)
        finally:
            try:
                current = winreg.QueryValueEx(key, name)
            except FileNotFoundError:
                current = None
            if current == (url, winreg.REG_SZ):
                if previous is None:
                    winreg.DeleteValue(key, name)
                else:
                    value, kind = previous
                    winreg.SetValueEx(key, name, 0, kind, value)


if __name__ == "__main__":
    main()
