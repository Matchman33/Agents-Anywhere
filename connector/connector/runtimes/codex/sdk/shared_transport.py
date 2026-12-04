"""Connect the stdio-based Codex SDK to a shared local app-server."""

from __future__ import annotations

import ipaddress
import json
import os
import sys
import threading
from collections.abc import Mapping
from pathlib import Path
from urllib.parse import urlsplit

from websockets.sync.client import ClientConnection, connect, unix_connect


def shared_transport_command(environment: Mapping[str, str]) -> tuple[str, ...] | None:
    if environment.get("CODEX_APP_SERVER_FORCE_CLI") == "1":
        return None
    bridge = (sys.executable, "-m", __name__)
    url = environment.get("CODEX_APP_SERVER_WS_URL")
    if url:
        parsed = urlsplit(url)
        host = parsed.hostname or ""
        if parsed.scheme not in {"ws", "wss"} or not host:
            raise ValueError("CODEX_APP_SERVER_WS_URL requires a WebSocket URL")
        if host != "localhost":
            try:
                local = ipaddress.ip_address(host).is_loopback
            except ValueError:
                local = False
            if not local:
                raise ValueError("The shared Codex app-server must listen on loopback")
        if parsed.username is not None or parsed.password is not None or parsed.query or parsed.fragment:
            raise ValueError("Use a local Codex WebSocket URL without credentials, query or fragment")
        return (*bridge, "websocket", url)
    if (
        sys.platform != "win32"
        and environment.get("CODEX_APP_SERVER_USE_LOCAL_DAEMON") == "1"
        and not environment.get("CODEX_CLI_PATH")
    ):
        home = Path(environment.get("CODEX_HOME") or Path.home() / ".codex")
        return (*bridge, "unix", str(home / "app-server-control" / "app-server-control.sock"))
    return None


def relay(connection: ClientConnection) -> None:
    def send() -> None:
        # A remote close must also end this process while its parent still owns stdin.
        # A separate descriptor keeps the reader independent of Python's stdio teardown.
        try:
            with os.fdopen(os.dup(sys.stdin.fileno()), "rb") as source:
                for line in source:
                    connection.send(line.rstrip(b"\r\n").decode("utf-8"))
        finally:
            connection.close()

    threading.Thread(target=send, daemon=True).start()
    for frame in connection:
        if not isinstance(frame, str):
            raise TypeError("Codex app-server returned a binary WebSocket message")
        if "\n" in frame or "\r" in frame:
            frame = json.dumps(json.loads(frame), separators=(",", ":"))
        sys.stdout.buffer.write(frame.encode("utf-8") + b"\n")
        sys.stdout.buffer.flush()


if __name__ == "__main__":
    mode, endpoint = sys.argv[1:]
    if mode == "unix":
        socket = unix_connect(path=endpoint, uri="ws://localhost/rpc", max_size=None)
    else:
        socket = connect(endpoint, proxy=None, max_size=None)
    with socket:
        relay(socket)
