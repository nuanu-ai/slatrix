# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["aiohttp==3.14.5", "matrix-synapse==1.165.0"]
#
# # Synapse's own build strips its library, and macOS 27.2 doesn't load the result.
# [tool.uv.extra-build-variables]
# matrix-synapse = { CARGO_PROFILE_RELEASE_STRIP = "none" }
# ///
"""uv run android/tests/reading.py --serial emulator-5554, after :app:assembleDebug.

Taps through the real app on an emulator, as a person does, and asks a private Synapse what became read. It replaces the
debug app on that emulator, data included.
"""

import argparse
import asyncio
import json
import re
import secrets
import socket
import subprocess
import sys
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/tests/delivery"))
from probe import homeserver, matrix, register  # noqa: E402

APK = ROOT / "android/app/build/outputs/apk/debug/app-debug.apk"
APP = "ai.nuanu.slatrix.dev"
OWNER = "@owner:test.invalid"


class Phone:
    def __init__(self, serial):
        self.serial = serial
        if "1" not in (self.adb("shell", "getprop", name).strip() for name in ("ro.boot.qemu", "ro.kernel.qemu")):
            raise SystemExit(f"{serial} is not an emulator: this would wipe the debug app on it")

    def adb(self, *args):
        return subprocess.run(["adb", "-s", self.serial, *args], check=True, capture_output=True, text=True).stdout

    def install(self):
        subprocess.run(["adb", "-s", self.serial, "uninstall", APP], capture_output=True)
        self.adb("install", "-g", str(APK))

    def launch(self):
        self.adb("shell", "am", "start", "-W", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
                 "-n", APP + "/ai.nuanu.slatrix.MainActivity")

    def quit(self):
        self.adb("shell", "am", "force-stop", APP)

    def resumed(self):
        return bool(re.search(r"topResumedActivity=.*" + re.escape(APP) + "/", self.adb("shell", "dumpsys", "activity", "activities")))

    def night(self, *mode):
        """The night mode, set to `mode` if given."""
        return self.adb("shell", "cmd", "uimode", "night", *mode).split()[-1]

    def activity(self):
        """Which instance of the Activity there is; Android makes another when the night mode changes."""
        found = re.search(r"Local Activity (\w+)", self.adb("shell", "dumpsys", "activity", APP + "/ai.nuanu.slatrix.MainActivity"))
        return found and found[1]

    def key(self, name):
        self.adb("shell", "input", "keyevent", "KEYCODE_" + name)

    def swipe(self, start, end):
        """Between two heights, in shares of the screen; slow enough not to fling."""
        width, height = map(int, re.findall(r"(\d+)x(\d+)", self.adb("shell", "wm", "size"))[-1])
        self.adb("shell", "input", "swipe", *(str(int(at)) for at in (width / 2, height * start, width / 2, height * end, 600)))

    def find(self, label):
        """The middle of what a screen reader calls `label`, a pattern, or None."""
        dump = subprocess.run(["adb", "-s", self.serial, "exec-out", "uiautomator", "dump", "/dev/tty"], capture_output=True, text=True).stdout
        if "</hierarchy>" not in dump:
            return None
        for node in ET.fromstring(dump[dump.index("<?xml") : dump.index("</hierarchy>") + 12]).iter("node"):
            if any(re.search(label, node.get(name, "")) for name in ("text", "content-desc")):
                left, top, right, bottom = map(int, re.findall(r"\d+", node.get("bounds")))
                return (left + right) // 2, (top + bottom) // 2

    async def shows(self, label):
        for _ in range(30):
            if found := self.find(label):
                return found
            await asyncio.sleep(0.3)
        raise SystemExit(f"FAILED: nothing on screen says {label}")

    async def tap(self, label):
        """Finds `label`, and returns what taps it."""
        where = map(str, await self.shows(label))
        return lambda: self.adb("shell", "input", "tap", *where)

    async def fill(self, label, text):
        (await self.tap(label))()
        self.adb("shell", "input", "text", text)
        self.key("ENTER")


async def until(met, what):
    for _ in range(50):
        if met():
            return
        await asyncio.sleep(0.2)
    raise SystemExit(f"FAILED: {what}")


async def check(directory, phone):
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    async with homeserver(directory, port) as http:
        password = secrets.token_hex(16)
        bot, owner = await register(http, "bot"), await register(http, "owner", password)

        async def send(room, body, thread=None):
            path = f"/rooms/{quote(room, safe='')}/send/m.room.message/{uuid.uuid4()}"
            content = {"msgtype": "m.text", "body": body}
            if thread:
                content["m.relates_to"] = {"rel_type": "m.thread", "event_id": thread}
            return (await matrix(http, "PUT", path, bot, content))["event_id"]

        async def channel(name):
            made = await matrix(http, "POST", "/createRoom", bot, {"name": name, "invite": [OWNER]})
            room = made["room_id"]
            await matrix(http, "POST", "/join/" + quote(room, safe=""), owner, {})
            for number in range(45):
                await send(room, f"{number}. " + "A report long enough to wrap over a few lines. " * 6)
            return room

        fresh = iter(range(1, 10000))

        async def unread(room, thread=None):
            """What the server tells the owner's other devices is unread. GET /notifications mixes up a room's receipts with its threads'."""
            # Synapse answers a repeated /sync from its cache for two minutes, so each asks a little differently.
            asked = json.dumps({"room": {"timeline": {"limit": next(fresh), "unread_thread_notifications": True}}})
            found = (await matrix(http, "GET", "/sync?filter=" + quote(asked), owner))["rooms"]["join"][room]
            counts = found.get("unread_thread_notifications", {}).get(thread, {}) if thread else found["unread_notifications"]
            return counts.get("notification_count", 0)

        async def becomes_read(step, room, thread=None):
            for _ in range(75):
                if await unread(room, thread) == 0:
                    return print("ok:", step, flush=True)
                await asyncio.sleep(0.2)
            raise SystemExit(f"FAILED: {step}: {await unread(room, thread)} still unread")

        async def reads(step, act, room, thread=None, waiting=1):
            """`act` reads it, and nothing did before."""
            if (left := await unread(room, thread)) != waiting:
                raise SystemExit(f"FAILED: before {step}: {left} unread, not {waiting}")
            act()
            await becomes_read(step, room, thread)

        async def stays_unread(step, room, thread=None):
            await asyncio.sleep(2)
            if (left := await unread(room, thread)) != 1:
                raise SystemExit(f"FAILED: {step}: {left} unread, not 1")
            print("ok:", step, flush=True)

        alpha, beta, gamma = await channel("alpha"), await channel("beta"), await channel("gamma")
        untouched = await unread(gamma)
        night = phone.night()
        phone.adb("reverse", f"tcp:{port}", f"tcp:{port}")
        try:
            phone.install()
            phone.launch()
            await phone.fill("^Homeserver$", f"http://127.0.0.1:{port}")
            await phone.fill("^Username$", "owner")
            await phone.fill("^Password$", password)
            await reads("opening a channel reads it", await phone.tap(r"\balpha\b"), alpha, waiting=untouched)
            phone.key("BACK")
            await reads("opening the next one reads it", await phone.tap(r"\bbeta\b"), beta, waiting=untouched)
            await send(alpha, "While you are in beta")
            await stays_unread("what comes to a channel that isn't open stays unread", alpha)
            phone.key("BACK")
            await reads("coming back reads it", await phone.tap(r"\balpha\b"), alpha)

            await send(alpha, "While you are at the end")
            await becomes_read("what comes while the end is on screen is read", alpha)
            phone.swipe(0.35, 0.75)
            phone.swipe(0.35, 0.75)
            await send(alpha, "While you are scrolled up")
            await phone.shows("^1 new message")
            await stays_unread("what comes while scrolled up stays unread", alpha)
            await reads("going down to it reads it", await phone.tap("^1 new message"), alpha)

            phone.key("HOME")
            await until(lambda: not phone.resumed(), "the app is still in front after Home")
            await send(alpha, "While the app is in the background")
            await stays_unread("what comes in the background stays unread", alpha)
            await reads("returning to the app reads it", phone.launch, alpha)

            phone.quit()
            await send(alpha, "While the app is closed")
            phone.launch()
            await phone.shows(r"\bbeta\b")
            await stays_unread("after a restart, a channel nobody opened stays unread", alpha)
            if (left := [await unread(beta), await unread(gamma)]) != [0, untouched]:
                raise SystemExit(f"FAILED: a restart changed what is read: {left}, not {[0, untouched]}")
            await reads("opening it after a restart reads it", await phone.tap(r"\balpha\b"), alpha)

            older = await send(alpha, "The root of an older thread")
            await send(alpha, "A reply nobody opens", older)
            root = await send(alpha, "The root of a thread")
            await becomes_read("the root of a thread is read as it comes", alpha)
            await send(alpha, "A reply", root)
            await send(alpha, "Another reply", root)
            await reads("opening a thread reads it", await phone.tap("2 replies"), alpha, root, waiting=2)
            await stays_unread("another thread stays unread", alpha, older)
            await send(alpha, "While the thread is open")
            await stays_unread("what comes to the channel under the thread stays unread", alpha)
            await reads("closing the thread reads it", lambda: phone.key("BACK"), alpha)

            before = phone.activity()
            phone.night("no" if night == "yes" else "yes")
            await until(lambda: phone.activity() not in (None, before), "Android didn't rebuild the screen")
            await send(alpha, "After Android rebuilt the screen")
            await becomes_read("a rebuilt screen reads what comes", alpha)
        except BaseException:
            print(phone.adb("logcat", "-d", "-t", "200"), file=sys.stderr)
            raise
        finally:
            phone.quit()
            phone.night(night)
            phone.adb("reverse", "--remove", f"tcp:{port}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--serial", required=True, help="the emulator to use, from adb devices")
    serial = parser.parse_args().serial
    # A short path: a Unix socket's can't be long.
    with TemporaryDirectory(prefix="slatrix-reading-", dir="/tmp") as directory:
        asyncio.run(check(Path(directory).resolve(), Phone(serial)))
