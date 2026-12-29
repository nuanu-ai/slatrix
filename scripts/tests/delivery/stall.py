# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["aiohttp==3.14.5", "hypercorn==0.17.3", "matrix-synapse==1.165.0"]
#
# # Synapse's own build strips its library, and macOS 27.2 doesn't load the result.
# [tool.uv.extra-build-variables]
# matrix-synapse = { CARGO_PROFILE_RELEASE_STRIP = "none" }
# ///
"""uv run scripts/tests/delivery/stall.py [--within SECONDS]

A reader syncs through the pinned Matrix SDK over HTTP/2, as it does with a real server. Its connection then goes silent
without closing, which is what a VPN that reconnects leaves behind, and a message sent after that has to reach it in time.
"""

import argparse
import asyncio
import os
import subprocess
import time
from contextlib import asynccontextmanager
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote

from hypercorn.asyncio import serve
from hypercorn.config import Config
from yarl import URL

from probe import HERE, ROOT, UPSTREAM, homeserver, kill, matrix, register


def front(http):
    """The homeserver behind TLS, which is where a client agrees on HTTP/2."""

    async def app(scope, receive, send):
        if scope["type"] == "lifespan":
            while (await receive())["type"] != "lifespan.shutdown":
                await send({"type": "lifespan.startup.complete"})
            return await send({"type": "lifespan.shutdown.complete"})
        body = b""
        while True:
            message = await receive()
            body += message.get("body", b"")
            if not message.get("more_body"):
                break
        headers = {k.decode(): v.decode() for k, v in scope["headers"] if k in (b"authorization", b"content-type")}
        target = scope["raw_path"].decode() + "?" + scope["query_string"].decode()
        async with http.request(
            scope["method"], URL(UPSTREAM + target, encoded=True), headers=headers, data=body
        ) as response:
            payload = await response.read()
            await send(
                {
                    "type": "http.response.start",
                    "status": response.status,
                    "headers": [(b"content-type", b"application/json")],
                }
            )
            await send({"type": "http.response.body", "body": payload})

    return app


@asynccontextmanager
async def path_to(port):
    """A TCP path to `port`, and a way to make every connection open on it so far go silent: nothing passes either way
    any more, and nothing closes."""
    connections, silent, carrying = set(), set(), set()

    async def carry(source, sink, connection):
        while data := await source.read(65536):
            if connection in silent:
                await asyncio.Future()
            sink.write(data)
            await sink.drain()

    async def accept(reader, writer):
        carrying.add(asyncio.current_task())
        connections.add(writer)
        far_reader, far_writer = await asyncio.open_connection("127.0.0.1", port)
        ways = [
            asyncio.create_task(carry(reader, far_writer, writer)),
            asyncio.create_task(carry(far_reader, writer, writer)),
        ]
        try:
            await asyncio.wait(ways, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for way in ways:
                way.cancel()
            writer.close()
            far_writer.close()

    server = await asyncio.start_server(accept, "127.0.0.1", 0)
    try:
        yield server.sockets[0].getsockname()[1], lambda: silent.update(connections)
    finally:
        for task in carrying:
            task.cancel()
        server.close()


async def run(binary, within):
    # The silenced connection never finishes closing, and asyncio would print that as an error at the end.
    asyncio.get_running_loop().set_exception_handler(
        lambda loop, context: isinstance(context.get("exception"), TimeoutError) or loop.default_exception_handler(context)
    )
    with TemporaryDirectory(prefix="slatrix-", dir="/tmp") as tmp:
        directory = Path(tmp)
        key, certificate = directory / "front.key", directory / "front.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost"]
            + ["-keyout", key, "-out", certificate],
            check=True,
            capture_output=True,
        )
        async with homeserver(directory) as http:
            sender, reader = await register(http, "sender"), await register(http, "reader")
            created = await matrix(http, "POST", "/createRoom", sender, {"invite": ["@reader:test.invalid"]})
            room = created["room_id"]

            async def send(body):
                path = f"/rooms/{quote(room, safe='')}/send/m.room.message/{body}"
                await matrix(http, "PUT", path, sender, {"msgtype": "m.text", "body": body})

            config = Config()
            config.bind = ["127.0.0.1:0"]
            config.certfile, config.keyfile = str(certificate), str(key)
            config.accesslog = config.errorlog = None
            stop = asyncio.Event()
            listening = config.create_sockets().secure_sockets[0]
            secure = listening.getsockname()[1]
            config.bind = [f"fd://{listening.detach()}"]
            serving = asyncio.create_task(serve(front(http), config, shutdown_trigger=stop.wait))
            process = None
            try:
                async with path_to(secure) as (port, go_silent):
                    process = await asyncio.create_subprocess_exec(
                        binary,
                        f"https://localhost:{port}",
                        room,
                        str(directory / "store"),
                        env={**os.environ, "DELIVERY_TEST_TOKEN": reader},
                        stdin=asyncio.subprocess.PIPE,
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.DEVNULL,
                    )

                    async def said(line, seconds):
                        try:
                            async with asyncio.timeout(seconds):
                                while (heard := await process.stdout.readline()) != line.encode() + b"\n":
                                    if not heard:
                                        raise RuntimeError(f"The reader exited before {line!r}")
                        except TimeoutError as error:
                            raise TimeoutError(f"The reader didn't say {line!r} within {seconds} s") from error

                    await said("READY", 60)
                    await send("before")
                    await said("GOT before", 30)
                    go_silent()
                    await send("after")
                    start = time.monotonic()
                    await said("GOT after", within)
                    print(f"A message reached the reader {time.monotonic() - start:.0f} s after its connection went silent")
            finally:
                if process is not None:
                    await kill(process)
                stop.set()
                await serving


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Silence the pinned Matrix SDK's connection to a private Synapse.")
    parser.add_argument("--within", type=float, default=40, help="seconds the message may take")
    args = parser.parse_args()
    subprocess.run([ROOT / "scripts/build-sdk.sh"], cwd=ROOT, check=True)
    build = ["swift", "build", "--package-path", str(HERE), "--disable-keychain"]
    subprocess.run(build, check=True)
    binary = Path(subprocess.check_output(build + ["--show-bin-path"], text=True).strip()) / "StallReader"
    asyncio.run(run(binary, args.within))
