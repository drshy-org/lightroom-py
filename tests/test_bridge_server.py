"""Bridge server lifecycle and /health endpoint."""

from __future__ import annotations

import socket

import httpx
import pytest

from lightroom.bridge.server import LocalBridgeServer


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@pytest.mark.asyncio
async def test_health_endpoint() -> None:
    port = _free_port()
    server = LocalBridgeServer(host="127.0.0.1", port=port)
    await server.start()
    try:
        async with httpx.AsyncClient() as client:
            resp = await client.get(f"http://127.0.0.1:{port}/health", timeout=5)
        assert resp.status_code == 200
        body = resp.json()
        assert body["ok"] is True
        assert "version" in body
    finally:
        await server.stop()


@pytest.mark.asyncio
async def test_poll_sends_unicode_as_utf8() -> None:
    server = LocalBridgeServer(port=_free_port())
    await server.start()
    try:
        name = '示例 "Café" 📷'
        await server.enqueue("library.make_virtual_copy", {"copy_name": name})
        async with httpx.AsyncClient(base_url=f"http://127.0.0.1:{server.port}") as client:
            handshake = await client.post("/handshake", json={"token": server.token})
            params = {"token": server.token, "session_id": handshake.json()["session_id"]}
            response = await client.get("/poll", params=params)
        # A Python JSON round trip alone would also accept escapes the Lua decoder loses.
        assert "示例".encode() in response.content
        assert "📷".encode() in response.content
        assert response.json()["params"]["copy_name"] == name
    finally:
        await server.stop()
