#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["zulip==0.9.1"]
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

from collections import deque
from dataclasses import dataclass
import logging
import os
from pathlib import Path
import re
import socket
import stat
import subprocess
import sys
import time
from typing import Any
import zulip

TABS_SOCKET = "tabs"
BOT_SOCKET = "zulip-tabs"
BOT_SESSION = "bot"
TMUX_TIMEOUT = 5.0
POLL_INTERVAL = 2.0
EDIT_INTERVAL = 3.0
RENAME_INTERVAL = 30.0
RATE_WINDOW = 60.0
# zulip cloud allows ~200 reqs/min; stay at or below 2/s
MAX_REQS_PER_MIN = 120
SCREEN_LINES = 40
# zulip allows 10000 chars; capped at 2000 so screens stay readable on a phone
MAX_MSG_LEN = 2000
# zulip enforces a 60-char topic limit
MAX_TOPIC_LEN = 60
WINDOW_FORMAT = "#{window_id}\t#{window_index}\t#{pane_current_command}\t#{@tabs_agent}\t#{@tabs_state}"
TOPIC_SEP = " \u00b7 "
RESOLVED_PREFIX = "\u2714 "
TOPIC_RE = re.compile(r"^.+ \u00b7 (@\d+)$")
OK_REACTION = "check"
FAIL_REACTION = "cross_mark"
STATE_LABELS = {"feedback": "waiting for you", "working": "working", "idle": "idle"}
HELP_TEXT = "\n".join([
    "!keys K1 K2 ... - send tmux keys",
    "!new - open a new tmux window",
    "!close - close this tmux window",
    "!help - show this help",
])

log = logging.getLogger("zulip-tabs")


@dataclass(frozen=True)
class Window:
    window_id: str
    index: int
    command: str
    agent: str
    state: str


@dataclass
class TabState:
    window_id: str
    topic: str
    last_rename: float = -RENAME_INTERVAL
    screen_msg_id: int | None = None
    last_content: str = ""
    last_edit: float = -EDIT_INTERVAL
    last_state: str | None = None
    screen_mentioned: bool = False
    fresh_screen: bool = False
    closed: bool = False


def short_host() -> str:
    # strip any domain suffix so stream names stay short
    return socket.gethostname().split(".")[0]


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


def parse_topic(topic: str | None) -> str | None:
    # extract tmux window id suffix, ignoring resolved topics
    text = (topic or "").strip()
    if text.startswith("\u2714"):
        return None
    m = TOPIC_RE.match(text)
    return m.group(1) if m else None


def format_screen(window: Window, raw: str, mention_owner_id: int | None) -> str:
    # strip trailing blank lines and keep the bottom screen lines
    lines = raw.splitlines()
    while lines and not lines[-1].strip():
        lines.pop()
    lines = [line.replace("```", "``\u200b`") for line in lines[-SCREEN_LINES:]]

    # build header with state, agent, and optional zulip user-id mention
    state_text = STATE_LABELS.get(window.state or "idle", window.state or "idle")
    base = f"{state_text} \u00b7 {window.agent or 'shell'}"
    header = f"@**|{mention_owner_id}** {base}" if mention_owner_id is not None else base

    # accumulate lines from the bottom up to fit the message budget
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

    # assemble final code block and assert size bound
    body = "\n".join(reversed(kept)) or " "
    content = f"{prefix}{body}{suffix}"
    assert len(content) <= MAX_MSG_LEN, "screen exceeds message limit"
    return content


def run_tmux(socket_name: str, *args: str) -> tuple[int, str, str]:
    # spawn tmux synchronously without a shell because zulip client is synchronous
    try:
        res = subprocess.run(
            ["tmux", "-L", socket_name, *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=TMUX_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return -1, "", "tmux timed out"
    return res.returncode, res.stdout, res.stderr


def list_windows() -> list[Window] | None:
    # query live tmux windows in index order
    rc, out, _ = run_tmux(TABS_SOCKET, "list-windows", "-F", WINDOW_FORMAT)
    if rc != 0:
        return None

    # parse tab-separated tmux window rows
    windows: list[Window] = []
    for line in out.splitlines():
        wid, idx, cmd, agent, state = line.split("\t")
        windows.append(Window(wid, int(idx), cmd, agent, state))
    return windows


class TabsBot:
    def __init__(self, client: Any, bot_id: int, owner_id: int) -> None:
        # initialize state for stream reconciliation, events, and rate budget
        self.client = client
        self.bot_id = bot_id
        self.owner_id = owner_id
        self.host = short_host()
        self.stream_name = f"tabs-{self.host}"
        self.stream_id: int | None = None
        self.queue_id: str | None = None
        self.last_event_id = -1
        self.tabs: dict[str, TabState] = {}
        self.tabs_unreachable = False
        self.req_times: deque[float] = deque()

    def prune_rate(self, now: float) -> None:
        # drop request timestamps older than the sliding window
        cutoff = now - RATE_WINDOW
        while self.req_times and self.req_times[0] <= cutoff:
            self.req_times.popleft()

    def record_req(self) -> None:
        # record an outgoing zulip api call against the rate budget
        now = time.monotonic()
        self.prune_rate(now)
        self.req_times.append(now)

    def over_budget(self, now: float) -> bool:
        # true when recent api calls reach the per-minute cap
        self.prune_rate(now)
        return len(self.req_times) >= MAX_REQS_PER_MIN

    def ensure_stream(self) -> int | None:
        # return immediately once the stream is ready and topics are reconciled
        if self.stream_id is not None:
            return self.stream_id

        # create or subscribe both bot and owner to the private host stream
        self.record_req()
        sub_res = self.client.add_subscriptions(
            streams=[{"name": self.stream_name}],
            principals=[self.bot_id, self.owner_id],
            invite_only=True,
        )
        if sub_res.get("result") != "success":
            log.warning("add_subscriptions failed for %s: %s", self.stream_name, sub_res.get("msg", sub_res))
            return None

        # resolve numeric stream id and map existing suffixed topics
        self.record_req()
        id_res = self.client.get_stream_id(self.stream_name)
        if id_res.get("result") != "success":
            log.warning("get_stream_id failed for %s: %s", self.stream_name, id_res.get("msg", id_res))
            return None
        stream_id = int(id_res["stream_id"])
        self.record_req()
        topics_res = self.client.get_stream_topics(stream_id)
        if topics_res.get("result") != "success":
            log.warning("get_stream_topics failed: %s", topics_res.get("msg", topics_res))
            return None

        # reuse existing topics using max_id as screen anchor, collecting duplicates
        tabs: dict[str, TabState] = {}
        dups: list[tuple[str, int]] = []
        for entry in topics_res.get("topics", []):
            topic = str(entry.get("name", ""))
            wid = parse_topic(topic)
            if wid is None:
                continue
            max_id = int(entry["max_id"])
            if wid in tabs:
                dups.append((topic, max_id))
                continue
            tabs[wid] = TabState(window_id=wid, topic=topic, screen_msg_id=max_id)

        # commit state before resolving duplicates so retries never see partial tabs
        self.tabs = tabs
        self.stream_id = stream_id
        for topic, max_id in dups:
            self.resolve_topic(topic, max_id)
        return self.stream_id

    def resolve_topic(self, topic: str, msg_id: int | None) -> bool:
        # move a closed tab topic to zulip's resolved prefix
        if msg_id is None:
            return True
        self.record_req()
        res = self.client.update_message({
            "message_id": msg_id,
            "topic": f"{RESOLVED_PREFIX}{topic}",
            "propagate_mode": "change_all",
        })
        if res.get("result") == "success":
            return True
        log.warning("failed to resolve topic %s: %s", topic, res.get("msg", res))
        return False

    def safe_react(self, msg_id: int, emoji: str) -> None:
        # add an emoji reaction without failing the loop on api errors
        self.record_req()
        res = self.client.add_reaction({"message_id": msg_id, "emoji_name": emoji})
        if res.get("result") != "success":
            log.warning("failed to react with %s: %s", emoji, res.get("msg", res))

    def reply(self, topic: str, content: str) -> None:
        # send a short command reply into the same stream topic
        self.record_req()
        res = self.client.send_message({
            "type": "stream",
            "to": self.stream_name,
            "topic": topic,
            "content": content,
        })
        if res.get("result") != "success":
            log.warning("failed to reply in %s: %s", topic, res.get("msg", res))

    def post_fresh_screen(self, tab: TabState, window: Window, content: str, mention: bool, now: float) -> None:
        # send a new screen message at the bottom of the topic
        self.record_req()
        res = self.client.send_message({
            "type": "stream",
            "to": self.stream_name,
            "topic": tab.topic,
            "content": content,
        })
        if res.get("result") == "success":
            tab.screen_msg_id = int(res["id"])
            tab.last_content = content
            tab.last_edit = now
            tab.screen_mentioned = mention
            tab.last_state = window.state
            tab.fresh_screen = False
        else:
            log.warning("failed to send screen for %s: %s", tab.window_id, res.get("msg", res))

    def sync_rename(self, tab: TabState, window: Window, now: float) -> None:
        # defer topic renames to at most once per thirty seconds per topic
        pending_topic = topic_name(window)
        if pending_topic == tab.topic or now - tab.last_rename < RENAME_INTERVAL:
            return

        # update locally if no message has created the topic on zulip yet
        if tab.screen_msg_id is None:
            tab.topic = pending_topic
            return

        # move the entire topic and throttle subsequent attempts regardless of outcome
        tab.last_rename = now
        self.record_req()
        res = self.client.update_message({
            "message_id": tab.screen_msg_id,
            "topic": pending_topic,
            "propagate_mode": "change_all",
        })
        if res.get("result") == "success":
            tab.topic = pending_topic
        else:
            log.warning("failed to rename %s: %s", tab.window_id, res.get("msg", res))

    def sync_screen(self, tab: TabState, window: Window, now: float) -> None:
        # capture the active pane of the window and skip if tmux cannot read it
        rc, raw, _ = run_tmux(TABS_SOCKET, "capture-pane", "-p", "-J", "-t", window.window_id)
        if rc != 0:
            return

        # decide whether to post fresh or edit the current screen message
        turned_feedback = tab.last_state is not None and tab.last_state != "feedback" and window.state == "feedback"
        need_fresh = tab.screen_msg_id is None or tab.fresh_screen or turned_feedback
        mention = turned_feedback or (not need_fresh and tab.screen_mentioned and window.state == "feedback")
        content = format_screen(window, raw, self.owner_id if mention else None)
        if need_fresh:
            if self.over_budget(now):
                return
            self.post_fresh_screen(tab, window, content, mention, now)
            return

        # edit existing screen message, falling back to an unmentioned post on failure
        if content != tab.last_content and now - tab.last_edit >= EDIT_INTERVAL:
            if self.over_budget(now):
                tab.last_state = window.state
                return
            self.record_req()
            res = self.client.update_message({"message_id": tab.screen_msg_id, "content": content})
            tab.last_edit = now
            if res.get("result") == "success":
                tab.last_content = content
                tab.screen_mentioned = mention
            else:
                log.warning("edit failed for %s: %s", tab.window_id, res.get("msg", res))
                if res.get("code") != "RATE_LIMIT_HIT" and not self.over_budget(now):
                    fallback = format_screen(window, raw, None) if mention else content
                    self.post_fresh_screen(tab, window, fallback, False, now)
        tab.last_state = window.state

    def reconcile_once(self) -> None:
        # ensure the host stream exists and retry any previously closed tabs
        if self.ensure_stream() is None:
            return
        now = time.monotonic()
        for wid, tab in list(self.tabs.items()):
            if tab.closed and now - tab.last_rename >= RENAME_INTERVAL:
                tab.last_rename = now
                if self.resolve_topic(tab.topic, tab.screen_msg_id):
                    self.tabs.pop(wid)

        # query live tmux windows, keeping open topics if the server is down
        windows = list_windows()
        if windows is None:
            if not self.tabs_unreachable:
                log.warning("tmux tabs server is not running; keeping topics")
                self.tabs_unreachable = True
            return
        self.tabs_unreachable = False

        # mark vanished windows closed and resolve them immediately
        live_ids = {w.window_id for w in windows}
        for wid, tab in list(self.tabs.items()):
            if wid not in live_ids and not tab.closed:
                tab.closed = True
                tab.last_rename = now
                if self.resolve_topic(tab.topic, tab.screen_msg_id):
                    self.tabs.pop(wid)

        # register newly opened windows and synchronize names and screens
        for w in windows:
            tab = self.tabs.get(w.window_id)
            if tab is not None and tab.closed:
                continue
            if tab is None:
                tab = TabState(window_id=w.window_id, topic=topic_name(w))
                self.tabs[w.window_id] = tab
            self.sync_rename(tab, w, now)
            self.sync_screen(tab, w, now)

    def register_queue(self) -> bool:
        # register a message event queue narrowed to our host stream
        self.record_req()
        res = self.client.register(
            event_types=["message"],
            narrow=[["stream", self.stream_name]],
            apply_markdown=False,
        )
        if res.get("result") != "success":
            log.warning("failed to register event queue: %s", res.get("msg", res))
            self.queue_id = None
            return False
        self.queue_id = str(res["queue_id"])
        self.last_event_id = int(res["last_event_id"])
        return True

    def poll_events(self) -> None:
        # fetch pending stream message events non-blocking and re-register on expiry
        if self.stream_id is None:
            return
        if self.queue_id is None and not self.register_queue():
            return
        self.record_req()
        res = self.client.call_endpoint(
            url="events",
            method="GET",
            request={"queue_id": self.queue_id, "last_event_id": self.last_event_id, "dont_block": True},
            longpolling=False,
        )
        if res.get("result") != "success":
            if res.get("code") == "BAD_EVENT_QUEUE_ID":
                log.info("event queue expired; re-registering")
                self.queue_id = None
                self.register_queue()
            else:
                log.warning("get_events failed: %s", res.get("msg", res))
            return

        # advance last_event_id and dispatch each incoming stream message
        for event in res.get("events", []):
            self.last_event_id = max(self.last_event_id, int(event["id"]))
            if event.get("type") == "message":
                self.on_message(event["message"])

    def handle_command(self, msg_id: int, content: str, tab: TabState) -> None:
        # dispatch bang commands for tmux keys, windows, and help
        parts = content.strip().split()
        cmd, args = parts[0].lower(), parts[1:]
        match cmd:
            case "!keys":
                if not args:
                    self.reply(tab.topic, "usage: !keys K1 K2 ...")
                    self.safe_react(msg_id, FAIL_REACTION)
                    tab.fresh_screen = True
                    return
                rc, _, err = run_tmux(TABS_SOCKET, "send-keys", "-t", tab.window_id, "--", *args)
                if rc == 0:
                    self.safe_react(msg_id, OK_REACTION)
                    tab.fresh_screen = True
                else:
                    log.warning("send-keys failed for %s: %s", tab.window_id, err.strip())
                    self.safe_react(msg_id, FAIL_REACTION)
            case "!new":
                rc, out, err = run_tmux(TABS_SOCKET, "new-window", "-d", "-P", "-F", "#{window_id}")
                if rc != 0:
                    log.warning("new-window failed: %s", err.strip())
                    self.safe_react(msg_id, FAIL_REACTION)
                    return
                new_wid = out.strip()
                self.reconcile_once()
                new_tab = self.tabs.get(new_wid)
                text = f"opened #**{self.stream_name}>{new_tab.topic}**" if new_tab else "opened window, topic pending"
                self.reply(tab.topic, text)
                self.safe_react(msg_id, OK_REACTION)
                tab.fresh_screen = True
            case "!close":
                rc, _, err = run_tmux(TABS_SOCKET, "kill-window", "-t", tab.window_id)
                if rc == 0:
                    self.safe_react(msg_id, OK_REACTION)
                    tab.closed = True
                    tab.last_rename = time.monotonic()
                    tab.screen_msg_id = tab.screen_msg_id or msg_id
                    if self.resolve_topic(tab.topic, tab.screen_msg_id):
                        self.tabs.pop(tab.window_id, None)
                else:
                    log.warning("kill-window failed for %s: %s", tab.window_id, err.strip())
                    self.safe_react(msg_id, FAIL_REACTION)
            case "!help":
                self.reply(tab.topic, HELP_TEXT)
                self.safe_react(msg_id, OK_REACTION)
                tab.fresh_screen = True
            case _:
                self.reply(tab.topic, f"unknown command: {cmd} (try !help)")
                self.safe_react(msg_id, FAIL_REACTION)
                tab.fresh_screen = True

    def on_message(self, message: dict[str, Any]) -> None:
        # ignore non-owners and non-mirrored topics
        if message.get("sender_id") != self.owner_id:
            return
        wid = parse_topic(message.get("subject"))
        tab = self.tabs.get(wid) if wid is not None else None
        if tab is None or tab.closed:
            return
        content = str(message["content"])
        msg_id = int(message["id"])

        # dispatch bang commands separately from literal text input
        if content.startswith("!"):
            self.handle_command(msg_id, content, tab)
            return

        # flatten newlines into spaces, send literal text, then send enter
        line = content.replace("\r\n", " ").replace("\n", " ").replace("\r", " ")
        rc1, _, err1 = run_tmux(TABS_SOCKET, "send-keys", "-t", tab.window_id, "-l", "--", line)
        rc2, _, err2 = (0, "", "") if rc1 != 0 else run_tmux(TABS_SOCKET, "send-keys", "-t", tab.window_id, "Enter")
        if rc1 == 0 and rc2 == 0:
            self.safe_react(msg_id, OK_REACTION)
            tab.fresh_screen = True
        else:
            log.warning("text send failed for %s: %s", tab.window_id, (err1 or err2).strip())
            self.safe_react(msg_id, FAIL_REACTION)

    def run_forever(self) -> None:
        # poll tmux and zulip events in one plain synchronous loop
        log.info("starting zulip-tabs on %s (stream %s)", self.host, self.stream_name)
        while True:
            try:
                self.reconcile_once()
                self.poll_events()
            except KeyboardInterrupt:
                log.info("stopping zulip-tabs")
                return
            except Exception as exc:
                log.exception("unexpected error during loop: %s", exc)
            time.sleep(POLL_INTERVAL)


def bot_running() -> bool:
    # probe the dedicated zulip-tabs tmux socket for the bot session
    rc, _, _ = run_tmux(BOT_SOCKET, "has-session", "-t", BOT_SESSION)
    return rc == 0


def cmd_start() -> None:
    # launch the foreground bot inside a detached tmux session if stopped
    if bot_running():
        print(f"already running ({short_host()})")
        return
    script = str(Path(__file__).resolve())
    rc, _, err = run_tmux(BOT_SOCKET, "new-session", "-d", "-s", BOT_SESSION, "--", script, "run")
    assert rc == 0, f"failed to start bot: {err.strip()}"
    print(f"started ({short_host()})")


def cmd_stop() -> None:
    # terminate the detached bot tmux session if it is running
    if not bot_running():
        print(f"already stopped ({short_host()})")
        return
    rc, _, err = run_tmux(BOT_SOCKET, "kill-session", "-t", BOT_SESSION)
    assert rc == 0, f"failed to stop bot: {err.strip()}"
    print(f"stopped ({short_host()})")


def cmd_run() -> None:
    # load zuliprc with 0600 permissions and configure logging
    xdg = os.environ.get("XDG_CONFIG_HOME")
    zuliprc = (Path(xdg) if xdg else Path.home() / ".config") / "zulip-tabs" / "zuliprc"
    assert zuliprc.is_file(), f"missing zuliprc: {zuliprc}"
    mode = stat.S_IMODE(zuliprc.stat().st_mode)
    assert mode == 0o600, f"zuliprc must be mode 0600, got {oct(mode)}"
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

    # retry startup identity lookup on transient failures before entering the main loop
    client = None
    while True:
        try:
            if client is None:
                client = zulip.Client(config_file=str(zuliprc))
            profile = client.get_profile()
            if profile.get("result") != "success":
                log.warning("get_profile failed: %s", profile.get("msg", profile))
            else:
                bot_id = int(profile["user_id"])
                user_res = client.get_user_by_id(bot_id)
                if user_res.get("result") == "success":
                    owner_id = user_res["user"].get("bot_owner_id")
                    break
                log.warning("get_user_by_id failed: %s", user_res.get("msg", user_res))
        except KeyboardInterrupt:
            log.info("stopping zulip-tabs")
            return
        except Exception as exc:
            log.warning("startup lookup failed: %s", exc)
        time.sleep(POLL_INTERVAL)

    # require a bot owner and start the synchronous poll loop
    assert owner_id is not None, "bot has no owner"
    TabsBot(client, bot_id, int(owner_id)).run_forever()


def main() -> None:
    # dispatch the single cli subcommand
    match sys.argv[1:]:
        case ["run"]:
            cmd_run()
        case ["start"]:
            cmd_start()
        case ["stop"]:
            cmd_stop()
        case _:
            print("usage: zulip-tabs <run|start|stop>", file=sys.stderr)
            sys.exit(2)


if __name__ == "__main__":
    main()
