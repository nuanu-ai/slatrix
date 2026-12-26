# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["aiohttp==3.14.5", "matrix-synapse==1.165.0"]
#
# # Synapse's own build strips its library, and macOS 27.2 doesn't load the result.
# [tool.uv.extra-build-variables]
# matrix-synapse = { CARGO_PROFILE_RELEASE_STRIP = "none" }
# ///
"""uv run scripts/tests/delivery/reading.py, after scripts/test.sh has built the app.

Opens channels in the real Mac app, as a person does, and asks a private Synapse what became read. The app comes to the
front for about half a minute: only a window that is in front reads anything.
"""

import asyncio
import base64
import json
import os
import plistlib
import secrets
import shutil
import signal
import socket
import subprocess
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote

from probe import ROOT, homeserver, matrix, register

BUILD = ROOT / ".build/slatrix-spm/debug"
OWNER = "@owner:test.invalid"


def bundle(directory):
    """The debug build as an app of its own, so macOS never takes it for the installed one."""
    app = directory / "Slatrix Check.app"
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    shutil.copy(BUILD / "Slatrix", contents / "MacOS")
    shutil.copytree(BUILD / "Sparkle.framework", contents / "Frameworks/Sparkle.framework", symlinks=True)
    info = plistlib.loads((ROOT / "Config/Info.plist").read_bytes())
    for key in ("CFBundleURLTypes", "SUFeedURL"):
        del info[key]
    info |= {"CFBundleIdentifier": "ai.nuanu.slatrix.check", "SUEnableAutomaticChecks": False}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    binary = contents / "MacOS/Slatrix"
    subprocess.run(["install_name_tool", "-add_rpath", "@executable_path/../Frameworks", binary], check=True, capture_output=True)
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", app], check=True, capture_output=True)
    return app


class App:
    def __init__(self, app, home):
        self.app, self.home = app, home

    def open(self, room=None):
        link = ["matrix:roomid/" + quote(room[1:], safe="")] if room else []
        env = [f"--env={key}={self.home}" for key in ("HOME", "CFFIXED_USER_HOME")]
        # It warns that an app already open keeps its environment.
        subprocess.run(["open", "-a", self.app, *env, *link], check=True, capture_output=True)

    async def quit(self):
        found = subprocess.run(["pgrep", "-f", self.app / "Contents/MacOS/Slatrix"], capture_output=True, text=True)
        for pid in map(int, found.stdout.split()):
            os.kill(pid, signal.SIGTERM)
        while subprocess.run(["pgrep", "-f", self.app], capture_output=True).returncode == 0:
            await asyncio.sleep(0.1)


async def check(directory):
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    async with homeserver(directory, port) as http:
        bot, owner = await register(http, "bot"), await register(http, "owner")

        async def send(room, body):
            path = f"/rooms/{quote(room, safe='')}/send/m.room.message/{uuid.uuid4()}"
            content = {"msgtype": "m.text", "body": body}
            return (await matrix(http, "PUT", path, bot, content))["event_id"]

        async def channel(name):
            made = await matrix(http, "POST", "/createRoom", bot, {"name": name, "invite": [OWNER]})
            room = made["room_id"]
            await matrix(http, "POST", "/join/" + quote(room, safe=""), owner, {})
            for number in range(40):
                newest = await send(room, f"{number}. " + "A report long enough to wrap over a few lines. " * 6)
            return room, newest

        async def unread(room):
            """What the server tells the owner's other devices is unread."""
            found = await matrix(http, "GET", "/notifications?limit=200", owner)
            return sum(1 for one in found["notifications"] if one["room_id"] == room and not one["read"])

        async def becomes_read(room, step):
            for _ in range(75):
                if await unread(room) == 0:
                    return print("ok:", step, flush=True)
                await asyncio.sleep(0.2)
            # Only the app in front reads, and something else may have taken the front.
            front = subprocess.run("lsappinfo info -only name $(lsappinfo front)", shell=True, capture_output=True, text=True)
            raise SystemExit(f"FAILED: {step}: {await unread(room)} still unread, in front: {front.stdout.partition(' ASN')[0]}")

        async def stays_unread(room, step):
            await asyncio.sleep(2)
            if await unread(room) != 1:
                raise SystemExit(f"FAILED: {step}: {await unread(room)} unread, not 1")
            print("ok:", step, flush=True)

        alpha, _ = await channel("alpha")
        beta, _ = await channel("beta")
        home = directory / "home"
        data = home / "Library/Application Support/Slatrix Dev"
        data.mkdir(parents=True)
        session = {
            "accessToken": owner,
            "userId": OWNER,
            "deviceId": "OWNER",
            "homeserverUrl": f"http://127.0.0.1:{port}",
            "storeID": str(uuid.uuid4()).upper(),
            "storeKey": base64.b64encode(secrets.token_bytes(32)).decode(),
        }
        (data / "credentials.json").write_text(json.dumps({"version": 1, "session": session, "vaultKeys": {}}))
        (data / "credentials.json").chmod(0o600)
        app = App(bundle(directory), home)
        try:
            app.open()
            await asyncio.sleep(3)
            app.open(alpha)
            await becomes_read(alpha, "opening a channel reads it")
            app.open(beta)
            await becomes_read(beta, "opening the next one reads it")
            await send(alpha, "While you are in beta")
            await stays_unread(alpha, "what comes to a channel that isn't open stays unread")
            app.open(alpha)
            await becomes_read(alpha, "coming back reads it")
            await app.quit()
            await send(beta, "While the app is closed")
            app.open(alpha)
            await stays_unread(beta, "after a restart, a channel nobody opened stays unread")
            app.open(beta)
            await becomes_read(beta, "opening it after a restart reads it")
        finally:
            await app.quit()


if __name__ == "__main__":
    # A short path: a Unix socket's can't be long.
    with TemporaryDirectory(prefix="slatrix-reading-", dir="/tmp") as directory:
        asyncio.run(check(Path(directory).resolve()))
