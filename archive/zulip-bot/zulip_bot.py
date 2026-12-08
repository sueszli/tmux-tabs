#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["zulip==0.9.1", "tyro"]
# ///
#
# mirror tmux tabs into zulip topics so you can use them from your phone.
#
# setup:
#
# 1. create a zulip cloud organization at zulip.com/new
# 2. go to settings > organization permissions > message editing and set
#    editing and "Time limit for moving messages between topics" to any time
# 3. under settings > personal > bots, add a generic bot
# 4. download its zuliprc to ${XDG_CONFIG_HOME:-~/.config}/zulip-tabs/zuliprc
#    and run: chmod 600 "${XDG_CONFIG_HOME:-$HOME/.config}/zulip-tabs/zuliprc"
# 5. run ./zulip-bot/zulip_bot.py (foreground), --start (detached), or --stop

import logging
import os
import re
import socket
import stat
import subprocess
import time
from collections import deque
from collections.abc import Iterator
from dataclasses import dataclass
from enum import StrEnum
from pathlib import Path
from typing import Any

import tyro
import zulip


# ===----------------------------------------------------------------------=== #
# config and constants
# ===----------------------------------------------------------------------=== #


TABS_SOCKET = "tabs"
BOT_SOCKET = "zulip-tabs"
BOT_SESSION = "bot"
TMUX_TIMEOUT = 5.0
POLL_INTERVAL = 2.0
EDIT_INTERVAL = 3.0
RENAME_INTERVAL = 30.0
RATE_WINDOW = 60.0
# zulip cloud allows ~200 reqs/min, stay at or below 2/s
MAX_REQS_PER_MIN = 120
SCREEN_LINES = 40
# zulip allows 10000 chars, capped at 2000 so screens stay readable on a phone
MAX_MSG_LEN = 2000
# zulip enforces a 60-char topic limit
MAX_TOPIC_LEN = 60
WINDOW_FORMAT = "#{window_id}\t#{window_index}\t#{pane_current_command}\t#{@tabs_agent}\t#{@tabs_state}"
TOPIC_SEP = " \u00b7 "
RESOLVED_PREFIX = "\u2714 "
TOPIC_RE = re.compile(r"^.+ \u00b7 (@\d+)$")
OK_REACTION = "check"
FAIL_REACTION = "cross_mark"
HELP_TEXT = "!keys K1 K2 ... - send tmux keys\n!new - open a new tmux window\n!close - close this tmux window\n!help - show this help"

log = logging.getLogger("zulip-bot")


class State(StrEnum):
    IDLE = "idle"
    WORKING = "working"
    FEEDBACK = "feedback"


STATE_LABELS = {State.FEEDBACK: "waiting for you", State.WORKING: "working", State.IDLE: "idle"}


@dataclass(frozen=True)
class Window:
    window_id: str
    index: int
    command: str
    agent: str
    state: State


@dataclass
class Tab:
    window_id: str
    topic: str
    last_rename: float = -RENAME_INTERVAL
    screen_msg_id: int | None = None
    last_content: str = ""
    last_edit: float = -EDIT_INTERVAL
    last_state: State | None = None
    screen_mentioned: bool = False
    fresh_screen: bool = False
    closed: bool = False


def short_host() -> str:
    return socket.gethostname().split(".")[0]


# ===----------------------------------------------------------------------=== #
# tmux
# ===----------------------------------------------------------------------=== #


class Tmux:
    @staticmethod
    def _run(socket_name: str, *args: str) -> tuple[int, str, str]:
        # spawn tmux synchronously without a shell because the zulip client is synchronous
        try:
            res = subprocess.run(["tmux", "-L", socket_name, *args], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=TMUX_TIMEOUT)
        except subprocess.TimeoutExpired:
            return -1, "", "tmux timed out"
        return res.returncode, res.stdout, res.stderr

    @staticmethod
    def list_windows() -> list[Window] | None:
        # query live tmux windows in index order
        rc, out, _ = Tmux._run(TABS_SOCKET, "list-windows", "-F", WINDOW_FORMAT)
        if rc != 0:
            return None
        states = {s.value: s for s in State}
        windows: list[Window] = []
        for line in out.splitlines():
            wid, idx, cmd, agent, state = line.split("\t")
            windows.append(Window(wid, int(idx), cmd, agent, states.get(state, State.IDLE)))
        return windows

    @staticmethod
    def capture(window_id: str) -> str | None:
        rc, raw, _ = Tmux._run(TABS_SOCKET, "capture-pane", "-p", "-J", "-t", window_id)
        return raw if rc == 0 else None

    @staticmethod
    def send_text(window_id: str, text: str) -> str | None:
        # flatten newlines into spaces, send literal text, then press enter
        line = text.replace("\r\n", " ").replace("\n", " ").replace("\r", " ")
        rc, _, err = Tmux._run(TABS_SOCKET, "send-keys", "-t", window_id, "-l", "--", line)
        if rc != 0:
            return err.strip()
        rc, _, err = Tmux._run(TABS_SOCKET, "send-keys", "-t", window_id, "Enter")
        return None if rc == 0 else err.strip()

    @staticmethod
    def send_keys(window_id: str, keys: list[str]) -> str | None:
        rc, _, err = Tmux._run(TABS_SOCKET, "send-keys", "-t", window_id, "--", *keys)
        return None if rc == 0 else err.strip()

    @staticmethod
    def new_window() -> str | None:
        rc, out, _ = Tmux._run(TABS_SOCKET, "new-window", "-d", "-P", "-F", "#{window_id}")
        return out.strip() if rc == 0 else None

    @staticmethod
    def kill_window(window_id: str) -> str | None:
        rc, _, err = Tmux._run(TABS_SOCKET, "kill-window", "-t", window_id)
        return None if rc == 0 else err.strip()

    @staticmethod
    def bot_running() -> bool:
        rc, _, _ = Tmux._run(BOT_SOCKET, "has-session", "-t", BOT_SESSION)
        return rc == 0

    @staticmethod
    def start_bot(script: Path) -> str | None:
        rc, _, err = Tmux._run(BOT_SOCKET, "new-session", "-d", "-s", BOT_SESSION, "--", str(script))
        return None if rc == 0 else err.strip()

    @staticmethod
    def stop_bot() -> str | None:
        rc, _, err = Tmux._run(BOT_SOCKET, "kill-session", "-t", BOT_SESSION)
        return None if rc == 0 else err.strip()


# ===----------------------------------------------------------------------=== #
# screen
# ===----------------------------------------------------------------------=== #


class Screen:
    @staticmethod
    def topic_name(window: Window) -> str:
        # normalize agent or command and leave room for window suffix and resolved prefix
        raw = window.agent or window.command or "shell"
        clean = re.sub(r"[^a-z0-9-]+", "-", raw.lower()).strip("-") or "tab"
        prefix = f"{window.index} "
        suffix = f"{TOPIC_SEP}{window.window_id}"
        room = MAX_TOPIC_LEN - len(RESOLVED_PREFIX) - len(prefix) - len(suffix)
        assert room > 0, "topic suffix exceeds topic limit"
        label = clean[:room].rstrip("-") or "tab"
        return f"{prefix}{label}{suffix}"

    @staticmethod
    def parse_topic(topic: str | None) -> str | None:
        # extract tmux window id suffix, ignoring resolved topics
        text = (topic or "").strip()
        if text.startswith("\u2714"):
            return None
        m = TOPIC_RE.match(text)
        return m.group(1) if m else None

    @staticmethod
    def format_screen(window: Window, raw: str, mention_owner_id: int | None) -> str:
        # strip trailing blank lines, escape fences, and fit bottom lines into message budget
        lines = raw.splitlines()
        while lines and not lines[-1].strip():
            lines.pop()
        lines = [line.replace("```", "``\u200b`") for line in lines[-SCREEN_LINES:]]
        base = f"{STATE_LABELS[window.state]}{TOPIC_SEP}{window.agent or 'shell'}"
        header = f"@**|{mention_owner_id}** {base}" if mention_owner_id is not None else base
        prefix = f"{header}\n```\n"
        suffix = "\n```"
        budget = MAX_MSG_LEN - len(prefix) - len(suffix)
        assert budget > 0, "screen header exceeds message limit"
        kept: list[str] = []
        used = 0
        for line in reversed(lines):
            extra = len(line) + (1 if kept else 0)
            if used + extra > budget:
                if not kept:
                    kept.append(line[-budget:])
                break
            kept.append(line)
            used += extra
        body = "\n".join(reversed(kept)) or " "
        content = f"{prefix}{body}{suffix}"
        assert len(content) <= MAX_MSG_LEN, "screen exceeds message limit"
        return content


# ===----------------------------------------------------------------------=== #
# bot
# ===----------------------------------------------------------------------=== #


class Bot:
    def __init__(self, client: Any, bot_id: int, owner_id: int) -> None:
        self.client = client
        self.bot_id = bot_id
        self.owner_id = owner_id
        self.host = short_host()
        self.stream_name = f"tabs-{self.host}"
        self.stream_id: int | None = None
        self.queue_id: str | None = None
        self.last_event_id = -1
        self.tabs: dict[str, Tab] = {}
        self.tabs_unreachable = False
        self.req_times: deque[float] = deque()

    def _prune_rate(self, now: float) -> None:
        cutoff = now - RATE_WINDOW
        while self.req_times and self.req_times[0] <= cutoff:
            self.req_times.popleft()

    def _record_req(self) -> None:
        now = time.monotonic()
        self._prune_rate(now)
        self.req_times.append(now)

    def _over_budget(self, now: float) -> bool:
        self._prune_rate(now)
        return len(self.req_times) >= MAX_REQS_PER_MIN

    def _post_screen(self, tab: Tab, window: Window, content: str, mention: bool, now: float) -> None:
        # send a new screen message at the bottom of the topic, clearing fresh_screen only on success
        self._record_req()
        res = self.client.send_message({"type": "stream", "to": self.stream_name, "topic": tab.topic, "content": content})
        if res.get("result") != "success":
            log.warning("failed to send screen for %s: %s", tab.window_id, res.get("msg", res))
            return
        tab.screen_msg_id = int(res["id"])
        tab.last_content = content
        tab.last_edit = now
        tab.screen_mentioned = mention
        tab.last_state = window.state
        tab.fresh_screen = False

    def _register_queue(self) -> bool:
        # register a message event queue narrowed to our host stream
        self._record_req()
        res = self.client.register(event_types=["message"], narrow=[["stream", self.stream_name]], apply_markdown=False)
        if res.get("result") != "success":
            log.warning("failed to register event queue: %s", res.get("msg", res))
            self.queue_id = None
            return False
        self.queue_id = str(res["queue_id"])
        self.last_event_id = int(res["last_event_id"])
        return True

    def resolve_topic(self, topic: str, msg_id: int | None) -> bool:
        # move a closed tab topic to zulip's resolved prefix
        if msg_id is None:
            return True
        self._record_req()
        res = self.client.update_message({"message_id": msg_id, "topic": f"{RESOLVED_PREFIX}{topic}", "propagate_mode": "change_all"})
        if res.get("result") == "success":
            return True
        log.warning("failed to resolve topic %s: %s", topic, res.get("msg", res))
        return False

    def ensure_stream(self) -> int | None:
        # subscribe bot and owner to the host stream and reconcile existing topics atomically
        if self.stream_id is not None:
            return self.stream_id
        self._record_req()
        sub_res = self.client.add_subscriptions(streams=[{"name": self.stream_name}], principals=[self.bot_id, self.owner_id], invite_only=True)
        if sub_res.get("result") != "success":
            log.warning("add_subscriptions failed for %s: %s", self.stream_name, sub_res.get("msg", sub_res))
            return None
        self._record_req()
        id_res = self.client.get_stream_id(self.stream_name)
        if id_res.get("result") != "success":
            log.warning("get_stream_id failed for %s: %s", self.stream_name, id_res.get("msg", id_res))
            return None
        stream_id = int(id_res["stream_id"])
        self._record_req()
        topics_res = self.client.get_stream_topics(stream_id)
        if topics_res.get("result") != "success":
            log.warning("get_stream_topics failed: %s", topics_res.get("msg", topics_res))
            return None
        tabs: dict[str, Tab] = {}
        dups: list[tuple[str, int]] = []
        for entry in topics_res.get("topics", []):
            topic = str(entry.get("name", ""))
            wid = Screen.parse_topic(topic)
            if wid is None:
                continue
            max_id = int(entry["max_id"])
            if wid in tabs:
                dups.append((topic, max_id))
                continue
            tabs[wid] = Tab(window_id=wid, topic=topic, screen_msg_id=max_id)
        # commit state before resolving duplicates so retries never see partial tabs
        self.tabs = tabs
        self.stream_id = stream_id
        for topic, max_id in dups:
            self.resolve_topic(topic, max_id)
        return self.stream_id

    def react(self, msg_id: int, emoji: str) -> None:
        self._record_req()
        res = self.client.add_reaction({"message_id": msg_id, "emoji_name": emoji})
        if res.get("result") != "success":
            log.warning("failed to react with %s: %s", emoji, res.get("msg", res))

    def reply(self, topic: str, content: str) -> None:
        self._record_req()
        res = self.client.send_message({"type": "stream", "to": self.stream_name, "topic": topic, "content": content})
        if res.get("result") != "success":
            log.warning("failed to reply in %s: %s", topic, res.get("msg", res))

    def sync_rename(self, tab: Tab, window: Window, now: float) -> None:
        # rename a topic at most once per thirty seconds, throttling even on failure
        pending = Screen.topic_name(window)
        if pending == tab.topic or now - tab.last_rename < RENAME_INTERVAL:
            return
        if tab.screen_msg_id is None:
            tab.topic = pending
            return
        tab.last_rename = now
        self._record_req()
        res = self.client.update_message({"message_id": tab.screen_msg_id, "topic": pending, "propagate_mode": "change_all"})
        if res.get("result") == "success":
            tab.topic = pending
        else:
            log.warning("failed to rename %s: %s", tab.window_id, res.get("msg", res))

    def sync_screen(self, tab: Tab, window: Window, raw: str, now: float) -> None:
        # post a fresh screen or edit the current one, falling back without mention on edit failure
        turned_feedback = tab.last_state is not None and tab.last_state != State.FEEDBACK and window.state == State.FEEDBACK
        need_fresh = tab.screen_msg_id is None or tab.fresh_screen or turned_feedback
        mention = turned_feedback or (not need_fresh and tab.screen_mentioned and window.state == State.FEEDBACK)
        content = Screen.format_screen(window, raw, self.owner_id if mention else None)
        if need_fresh:
            if not self._over_budget(now):
                self._post_screen(tab, window, content, mention, now)
            return
        tab.last_state = window.state
        if content == tab.last_content or now - tab.last_edit < EDIT_INTERVAL or self._over_budget(now):
            return
        self._record_req()
        res = self.client.update_message({"message_id": tab.screen_msg_id, "content": content})
        tab.last_edit = now
        if res.get("result") == "success":
            tab.last_content = content
            tab.screen_mentioned = mention
            return
        log.warning("edit failed for %s: %s", tab.window_id, res.get("msg", res))
        if res.get("code") == "RATE_LIMIT_HIT" or self._over_budget(now):
            return
        fallback = Screen.format_screen(window, raw, None) if mention else content
        self._post_screen(tab, window, fallback, False, now)

    def poll_events(self) -> Iterator[dict[str, Any]]:
        # fetch pending stream message events non-blocking and yield each as last_event_id advances
        if self.stream_id is None:
            return
        if self.queue_id is None and not self._register_queue():
            return
        self._record_req()
        res = self.client.call_endpoint(url="events", method="GET", request={"queue_id": self.queue_id, "last_event_id": self.last_event_id, "dont_block": True}, longpolling=False)
        if res.get("result") != "success":
            if res.get("code") == "BAD_EVENT_QUEUE_ID":
                log.info("event queue expired, re-registering")
                self.queue_id = None
                self._register_queue()
            else:
                log.warning("get_events failed: %s", res.get("msg", res))
            return
        for event in res.get("events", []):
            self.last_event_id = max(self.last_event_id, int(event["id"]))
            if event.get("type") == "message":
                yield event["message"]


# ===----------------------------------------------------------------------=== #
# loop
# ===----------------------------------------------------------------------=== #


def reconcile_once(bot: Bot) -> None:
    # synchronize live tmux windows with zulip topics and retry pending resolves
    if bot.ensure_stream() is None:
        return
    now = time.monotonic()
    for wid, tab in list(bot.tabs.items()):
        if tab.closed and now - tab.last_rename >= RENAME_INTERVAL:
            tab.last_rename = now
            if bot.resolve_topic(tab.topic, tab.screen_msg_id):
                bot.tabs.pop(wid)
    windows = Tmux.list_windows()
    if windows is None:
        if not bot.tabs_unreachable:
            log.warning("tmux tabs server is not running, keeping topics")
            bot.tabs_unreachable = True
        return
    bot.tabs_unreachable = False
    live_ids = {w.window_id for w in windows}
    for wid, tab in list(bot.tabs.items()):
        if wid not in live_ids and not tab.closed:
            tab.closed = True
            tab.last_rename = now
            if bot.resolve_topic(tab.topic, tab.screen_msg_id):
                bot.tabs.pop(wid)
    for w in windows:
        tab = bot.tabs.get(w.window_id)
        if tab is not None and tab.closed:
            continue
        if tab is None:
            tab = Tab(window_id=w.window_id, topic=Screen.topic_name(w))
            bot.tabs[w.window_id] = tab
        bot.sync_rename(tab, w, now)
        raw = Tmux.capture(w.window_id)
        if raw is not None:
            bot.sync_screen(tab, w, raw, now)


def handle_command(bot: Bot, msg_id: int, content: str, tab: Tab) -> None:
    # dispatch bang commands for tmux keys, windows, and help
    parts = content.strip().split()
    cmd, args = parts[0].lower(), parts[1:]
    match cmd:
        case "!keys":
            if not args:
                bot.reply(tab.topic, "usage: !keys K1 K2 ...")
                bot.react(msg_id, FAIL_REACTION)
                tab.fresh_screen = True
                return
            err = Tmux.send_keys(tab.window_id, args)
            if err is not None:
                log.warning("send-keys failed for %s: %s", tab.window_id, err)
                bot.react(msg_id, FAIL_REACTION)
                return
            bot.react(msg_id, OK_REACTION)
            tab.fresh_screen = True
        case "!new":
            new_wid = Tmux.new_window()
            if new_wid is None:
                log.warning("new-window failed")
                bot.react(msg_id, FAIL_REACTION)
                return
            reconcile_once(bot)
            new_tab = bot.tabs.get(new_wid)
            text = f"opened #**{bot.stream_name}>{new_tab.topic}**" if new_tab else "opened window, topic pending"
            bot.reply(tab.topic, text)
            bot.react(msg_id, OK_REACTION)
            tab.fresh_screen = True
        case "!close":
            err = Tmux.kill_window(tab.window_id)
            if err is not None:
                log.warning("kill-window failed for %s: %s", tab.window_id, err)
                bot.react(msg_id, FAIL_REACTION)
                return
            bot.react(msg_id, OK_REACTION)
            tab.closed = True
            tab.last_rename = time.monotonic()
            # use the command message as anchor when no screen was posted yet
            tab.screen_msg_id = tab.screen_msg_id or msg_id
            if bot.resolve_topic(tab.topic, tab.screen_msg_id):
                bot.tabs.pop(tab.window_id, None)
        case "!help":
            bot.reply(tab.topic, HELP_TEXT)
            bot.react(msg_id, OK_REACTION)
            tab.fresh_screen = True
        case _:
            bot.reply(tab.topic, f"unknown command: {cmd} (try !help)")
            bot.react(msg_id, FAIL_REACTION)
            tab.fresh_screen = True


def on_message(bot: Bot, message: dict[str, Any]) -> None:
    # route owner messages in mirrored topics to commands or literal tmux text
    if message.get("sender_id") != bot.owner_id:
        return
    wid = Screen.parse_topic(message.get("subject"))
    tab = bot.tabs.get(wid) if wid is not None else None
    if tab is None or tab.closed:
        return
    content = str(message["content"])
    msg_id = int(message["id"])
    if content.startswith("!"):
        handle_command(bot, msg_id, content, tab)
        return
    err = Tmux.send_text(tab.window_id, content)
    if err is not None:
        log.warning("text send failed for %s: %s", tab.window_id, err)
        bot.react(msg_id, FAIL_REACTION)
        return
    bot.react(msg_id, OK_REACTION)
    tab.fresh_screen = True


def run_loop(bot: Bot) -> None:
    # poll tmux and zulip events in one plain synchronous loop
    log.info("starting zulip-bot on %s (stream %s)", bot.host, bot.stream_name)
    while True:
        try:
            reconcile_once(bot)
            for message in bot.poll_events():
                on_message(bot, message)
        except KeyboardInterrupt:
            log.info("stopping zulip-bot")
            return
        except Exception as exc:
            log.exception("unexpected error during loop: %s", exc)
        time.sleep(POLL_INTERVAL)


# ===----------------------------------------------------------------------=== #
# main
# ===----------------------------------------------------------------------=== #


def load_identity() -> tuple[Any, int, int] | None:
    # validate zuliprc permissions and retry bot/owner lookup until zulip responds
    xdg = os.environ.get("XDG_CONFIG_HOME")
    zuliprc = (Path(xdg) if xdg else Path.home() / ".config") / "zulip-tabs" / "zuliprc"
    assert zuliprc.is_file(), f"missing zuliprc: {zuliprc}"
    mode = stat.S_IMODE(zuliprc.stat().st_mode)
    assert mode == 0o600, f"zuliprc must be mode 0600, got {oct(mode)}"
    client: Any = None
    while True:
        ready = False
        err: str | None = None
        try:
            client = client or zulip.Client(config_file=str(zuliprc))
            profile = client.get_profile()
            profile_ok = profile.get("result") == "success"
            bot_id = int(profile["user_id"]) if profile_ok else -1
            user_res = client.get_user_by_id(bot_id) if profile_ok else None
            user_ok = user_res is not None and user_res.get("result") == "success"
            raw_owner = user_res["user"].get("bot_owner_id") if user_ok else None
            owner_id = int(raw_owner) if raw_owner is not None else None
            err = None if user_ok else (f"get_profile failed: {profile.get('msg', profile)}" if not profile_ok else f"get_user_by_id failed: {user_res.get('msg', user_res) if user_res else None}")
            ready = user_ok
        except KeyboardInterrupt:
            log.info("stopping zulip-bot")
            return None
        except Exception as exc:
            err = f"startup lookup failed: {exc}"
        if ready:
            break
        log.warning("%s", err)
        try:
            time.sleep(POLL_INTERVAL)
        except KeyboardInterrupt:
            log.info("stopping zulip-bot")
            return None
    assert owner_id is not None, "bot has no owner"
    return client, bot_id, owner_id


def main(*, start: bool = False, stop: bool = False) -> None:
    # run the bot in the foreground, or start/stop its detached tmux session
    assert not (start and stop), "choose at most one of --start or --stop"
    if start:
        if Tmux.bot_running():
            print(f"already running ({short_host()})")
            return
        err = Tmux.start_bot(Path(__file__).resolve())
        assert err is None, f"failed to start bot: {err}"
        print(f"started ({short_host()})")
        return
    if stop:
        if not Tmux.bot_running():
            print(f"already stopped ({short_host()})")
            return
        err = Tmux.stop_bot()
        assert err is None, f"failed to stop bot: {err}"
        print(f"stopped ({short_host()})")
        return
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    identity = load_identity()
    if identity is None:
        return
    client, bot_id, owner_id = identity
    run_loop(Bot(client, bot_id, owner_id))


if __name__ == "__main__":
    tyro.cli(main)
