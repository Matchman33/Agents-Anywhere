from __future__ import annotations

import asyncio

import pytest
from connector.runtime_protocol import RuntimeConfig
from connector.runtimes.codex.sdk.client import sdk_client_from_config
from websockets.asyncio.server import serve


def test_shared_websocket_carries_sdk_frames_in_both_directions(monkeypatch):
    async def run():
        async def echo(socket):
            async for message in socket:
                await socket.send(message)

        async with serve(echo, "127.0.0.1", 0) as server:
            port = server.sockets[0].getsockname()[1]
            url = f"ws://127.0.0.1:{port}"
            monkeypatch.setenv("CODEX_APP_SERVER_WS_URL", url)
            config = RuntimeConfig(runtime="codex", revision=1, values={"useSystemCodex": False})
            client = sdk_client_from_config(config)
            assert client.uses_shared_app_server
            launch = client._client._client._sync.config.launch_args_override
            proc = await asyncio.create_subprocess_exec(
                *launch, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            )
            try:
                for frame in (b'{"id":1,"method":"initialize"}', b'{"method":"initialized"}'):
                    proc.stdin.write(frame + b"\n")
                    await proc.stdin.drain()
                    assert (await asyncio.wait_for(proc.stdout.readline(), 10)).rstrip() == frame
                proc.stdin.close()
                assert await asyncio.wait_for(proc.wait(), 10) == 0
            finally:
                if proc.returncode is None:
                    proc.kill()
                    await proc.wait()

    asyncio.run(run())


@pytest.mark.parametrize("env", [
    {},
    {"CODEX_APP_SERVER_FORCE_CLI": "1", "CODEX_APP_SERVER_WS_URL": "ws://localhost:8766"},
])
def test_private_stdio_is_default(monkeypatch, env):
    for key in ("CODEX_APP_SERVER_WS_URL", "CODEX_APP_SERVER_USE_LOCAL_DAEMON", "CODEX_APP_SERVER_FORCE_CLI"):
        monkeypatch.delenv(key, raising=False)
    config = RuntimeConfig(runtime="codex", revision=1, values={"useSystemCodex": False, "environment": env})
    assert not sdk_client_from_config(config).uses_shared_app_server
