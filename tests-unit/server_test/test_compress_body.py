"""Tests for response compression middleware."""

import pytest
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

from server import compress_body

pytestmark = pytest.mark.asyncio


@pytest.fixture
def app(tmp_path):
    js_path = tmp_path / "app.js"
    js_path.write_text("console.log('comfy');" * 100)
    png_path = tmp_path / "image.png"
    png_path.write_bytes(b"\x89PNG\r\n\x1a\n")

    async def json_handler(request):
        return web.json_response({"nodes": ["CheckpointLoaderSimple"] * 100})

    async def js_handler(request):
        return web.FileResponse(js_path)

    async def png_handler(request):
        return web.FileResponse(png_path)

    app = web.Application(middlewares=[compress_body])
    app.router.add_get("/json", json_handler)
    app.router.add_get("/app.js", js_handler)
    app.router.add_get("/image.png", png_handler)
    return app


async def test_compresses_json_body(app):
    async with TestClient(TestServer(app)) as client:
        response = await client.get("/json", headers={"Accept-Encoding": "gzip"})

        assert response.headers["Content-Encoding"] == "gzip"
        assert response.headers["Vary"] == "Accept-Encoding"
        assert len((await response.json())["nodes"]) == 100


async def test_compresses_static_javascript(app):
    async with TestClient(TestServer(app)) as client:
        response = await client.get("/app.js", headers={"Accept-Encoding": "gzip"})

        assert response.headers["Content-Encoding"] == "gzip"
        assert "console.log('comfy')" in await response.text()


async def test_skips_compression_without_accept_encoding(app):
    async with TestClient(TestServer(app)) as client:
        response = await client.get(
            "/app.js", headers={"Accept-Encoding": "identity"}
        )

        assert "Content-Encoding" not in response.headers
        assert response.headers["Vary"] == "Accept-Encoding"


async def test_skips_non_text_content(app):
    async with TestClient(TestServer(app)) as client:
        response = await client.get(
            "/image.png", headers={"Accept-Encoding": "gzip"}
        )

        assert "Content-Encoding" not in response.headers
        assert await response.read() == b"\x89PNG\r\n\x1a\n"
