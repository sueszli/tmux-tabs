#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["zulip==0.9.1", "tyro"]
# ///

import importlib.util
import os
import sys
import tempfile
from pathlib import Path
from typing import Any
from unittest.mock import Mock, patch

import tyro

SCRIPT_PATH = Path(__file__).resolve().parent.parent / "zulip-bot" / "zulip_bot.py"
spec = importlib.util.spec_from_file_location("zulip_bot", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
bot_mod = importlib.util.module_from_spec(spec)
sys.modules["zulip_bot"] = bot_mod
spec.loader.exec_module(bot_mod)

State = bot_mod.State
Window = bot_mod.Window
Tab = bot_mod.Tab
Screen = bot_mod.Screen
Tmux = bot_mod.Tmux
Bot = bot_mod.Bot


class FakeClient:
    def __init__(self) -> None:
        self.next_id = 100
        self.sent: list[dict[str, Any]] = []
        self.updates: list[dict[str, Any]] = []
        self.reactions: list[dict[str, Any]] = []
        self.endpoint_calls: list[dict[str, Any]] = []
        self.register_calls: list[dict[str, Any]] = []
        self.topics: list[dict[str, Any]] = []
        self.stream_id = 42
        self.sub_res: dict[str, Any] = {"result": "success"}
        self.stream_id_res: dict[str, Any] | None = None
        self.topics_res: dict[str, Any] | None = None
        self.send_res: dict[str, Any] | None = None
        self.update_res: dict[str, Any] | None = None
        self.react_res: dict[str, Any] = {"result": "success"}
        self.register_res: dict[str, Any] = {"result": "success", "queue_id": "q1", "last_event_id": 10}
        self.events_res: dict[str, Any] = {"result": "success", "events": []}

    def add_subscriptions(self, **kwargs: Any) -> dict[str, Any]:
        return self.sub_res

    def get_stream_id(self, name: str) -> dict[str, Any]:
        if self.stream_id_res is not None:
            return self.stream_id_res
        return {"result": "success", "stream_id": self.stream_id}

    def get_stream_topics(self, stream_id: int) -> dict[str, Any]:
        if self.topics_res is not None:
            return self.topics_res
        return {"result": "success", "topics": list(self.topics)}

    def send_message(self, msg: dict[str, Any]) -> dict[str, Any]:
        self.sent.append(msg)
        if self.send_res is not None:
            return self.send_res
        self.next_id += 1
        return {"result": "success", "id": self.next_id}

    def update_message(self, req: dict[str, Any]) -> dict[str, Any]:
        self.updates.append(req)
        if self.update_res is not None:
            return self.update_res
        return {"result": "success"}

    def add_reaction(self, req: dict[str, Any]) -> dict[str, Any]:
        self.reactions.append(req)
        return self.react_res

    def register(self, **kwargs: Any) -> dict[str, Any]:
        self.register_calls.append(kwargs)
        return self.register_res

    def call_endpoint(self, **kwargs: Any) -> dict[str, Any]:
        self.endpoint_calls.append(kwargs)
        return self.events_res


def make_bot(client: FakeClient | None = None) -> tuple[Bot, FakeClient]:
    c = client or FakeClient()
    with patch.object(bot_mod, "short_host", return_value="box"):
        return Bot(c, bot_id=1, owner_id=9), c


def test_topic_naming_and_parsing() -> None:
    w = Window("@3", 2, "bash", "Claude Code!", State.IDLE)
    topic = Screen.topic_name(w)
    assert topic == "2 claude-code \u00b7 @3", topic
    assert Screen.parse_topic(topic) == "@3"
    assert Screen.parse_topic(f"  {topic}  ") == "@3"
    assert Screen.parse_topic(f"{bot_mod.RESOLVED_PREFIX}{topic}") is None
    assert Screen.parse_topic("general") is None
    assert Screen.parse_topic(None) is None

    long_w = Window("@9999", 12, "zsh", "a" * 120, State.WORKING)
    long_topic = Screen.topic_name(long_w)
    assert len(bot_mod.RESOLVED_PREFIX + long_topic) <= bot_mod.MAX_TOPIC_LEN
    assert Screen.parse_topic(long_topic) == "@9999"

    fallback_w = Window("@1", 0, "", "", State.IDLE)
    assert Screen.topic_name(fallback_w) == "0 shell \u00b7 @1"


def test_screen_formatting() -> None:
    w = Window("@1", 1, "bash", "codex", State.FEEDBACK)
    raw = "\n".join([f"line {i}" for i in range(50)] + ["```fence```", "", "   "])
    out = Screen.format_screen(w, raw, 9)
    assert out.startswith("@**|9** waiting for you \u00b7 codex\n```\n")
    assert out.endswith("``\u200b`fence``\u200b`\n```")
    assert "line 0" not in out
    assert "line 49" in out
    assert len(out) <= bot_mod.MAX_MSG_LEN

    no_mention = Screen.format_screen(Window("@1", 1, "bash", "", State.IDLE), "", None)
    assert no_mention == "idle \u00b7 shell\n```\n \n```"

    huge = Screen.format_screen(Window("@1", 1, "bash", "pi", State.WORKING), "a" * 4000 + "z", None)
    assert len(huge) <= bot_mod.MAX_MSG_LEN
    assert huge.endswith("z\n```")


def test_list_windows_parsing() -> None:
    rows = "\n".join([
        "@1\t0\tbash\t\t",
        "@2\t1\tzsh\tclaude\tworking",
        "@3\t2\tpython\tcodex\tfeedback",
        "@4\t3\tsh\t\tbogus",
    ])
    with patch.object(Tmux, "_run", return_value=(0, rows, "")):
        windows = Tmux.list_windows()
    assert windows == [
        Window("@1", 0, "bash", "", State.IDLE),
        Window("@2", 1, "zsh", "claude", State.WORKING),
        Window("@3", 2, "python", "codex", State.FEEDBACK),
        Window("@4", 3, "sh", "", State.IDLE),
    ]

    with patch.object(Tmux, "_run", return_value=(1, "", "no server")):
        assert Tmux.list_windows() is None


def test_owner_lookup_retry_and_missing_owner() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        env = {"XDG_CONFIG_HOME": tmp}
        msg = ""
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", side_effect=KeyboardInterrupt()), patch.object(bot_mod.time, "sleep", side_effect=KeyboardInterrupt()):
            try:
                bot_mod.load_identity()
            except AssertionError as exc:
                msg = str(exc)
        assert "missing zuliprc" in msg, msg

        cfg_dir = Path(tmp) / "zulip-tabs"
        cfg_dir.mkdir()
        rc = cfg_dir / "zuliprc"
        rc.write_text("[api]\n", encoding="utf-8")
        rc.chmod(0o644)
        msg = ""
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", side_effect=KeyboardInterrupt()), patch.object(bot_mod.time, "sleep", side_effect=KeyboardInterrupt()):
            try:
                bot_mod.load_identity()
            except AssertionError as exc:
                msg = str(exc)
        assert "0600" in msg, msg

        rc.chmod(0o600)
        flaky = Mock()
        flaky.get_profile.side_effect = [
            RuntimeError("transient"),
            {"result": "error", "msg": "busy"},
            {"result": "success", "user_id": 7},
            {"result": "success", "user_id": 7},
            {"result": "success", "user_id": 7},
            {"result": "success", "user_id": 7},
            {"result": "success", "user_id": 7},
        ]
        flaky.get_user_by_id.side_effect = [
            {"result": "error", "msg": "retry"},
            {"result": "success"},
            {"result": "success", "user": None},
            {"result": "success", "user": {"bot_owner_id": "not-an-int"}},
            {"result": "success", "user": {"bot_owner_id": 99}},
        ]
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", return_value=flaky), patch.object(bot_mod.time, "sleep", side_effect=[None, None, None, None, None, None, KeyboardInterrupt()]) as sleep_mock:
            res = bot_mod.load_identity()
        assert res is not None
        _, bot_id, owner_id = res
        assert (bot_id, owner_id) == (7, 99)
        assert sleep_mock.call_count == 6

        no_owner = Mock()
        no_owner.get_profile.return_value = {"result": "success", "user_id": 7}
        no_owner.get_user_by_id.return_value = {"result": "success", "user": {"bot_owner_id": None}}
        msg = ""
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", return_value=no_owner), patch.object(bot_mod.time, "sleep", side_effect=KeyboardInterrupt()):
            try:
                bot_mod.load_identity()
            except AssertionError as exc:
                msg = str(exc)
        assert "owner" in msg, msg

        interrupt = Mock()
        interrupt.get_profile.side_effect = KeyboardInterrupt()
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", return_value=interrupt), patch.object(bot_mod.time, "sleep", side_effect=KeyboardInterrupt()):
            assert bot_mod.load_identity() is None

        retry_err = Mock()
        retry_err.get_profile.return_value = {"result": "error", "msg": "busy"}
        with patch.dict(os.environ, env), patch.object(bot_mod.zulip, "Client", return_value=retry_err), patch.object(bot_mod.time, "sleep", side_effect=KeyboardInterrupt()), patch.object(bot_mod.log, "info") as info_mock:
            assert bot_mod.load_identity() is None
        info_mock.assert_called_with("stopping zulip-bot")


def test_ensure_stream_atomic_and_restart_reuse_max_id() -> None:
    bot, client = make_bot()
    client.topics_res = {"result": "error", "msg": "boom"}
    assert bot.ensure_stream() is None
    assert bot.stream_id is None
    assert bot.tabs == {}

    client.topics_res = None
    client.topics = [
        {"name": "1 claude \u00b7 @1", "max_id": 501},
        {"name": "0 old \u00b7 @1", "max_id": 400},
        {"name": "\u2714 2 done \u00b7 @2", "max_id": 300},
    ]
    assert bot.ensure_stream() == 42
    assert set(bot.tabs) == {"@1"}
    assert bot.tabs["@1"].screen_msg_id == 501
    assert any(u["message_id"] == 400 and u["topic"].startswith(bot_mod.RESOLVED_PREFIX) for u in client.updates)

    client.updates.clear()
    bot.sync_rename(bot.tabs["@1"], Window("@1", 2, "bash", "codex", State.IDLE), now=100.0)
    assert len(client.updates) == 1
    assert client.updates[0]["message_id"] == 501
    assert client.updates[0]["topic"] == "2 codex \u00b7 @1"


def test_rename_throttle_on_failure() -> None:
    bot, client = make_bot()
    tab = Tab(window_id="@1", topic="0 bash \u00b7 @1", screen_msg_id=50)
    win = Window("@1", 1, "bash", "claude", State.IDLE)

    client.update_res = {"result": "error", "msg": "nope"}
    bot.sync_rename(tab, win, now=100.0)
    assert tab.topic == "0 bash \u00b7 @1"
    assert len(client.updates) == 1

    bot.sync_rename(tab, win, now=110.0)
    assert len(client.updates) == 1

    client.update_res = None
    bot.sync_rename(tab, win, now=130.0)
    assert len(client.updates) == 2
    assert tab.topic == "1 claude \u00b7 @1"


def test_resolve_on_close_with_retry() -> None:
    bot, client = make_bot()
    bot.stream_id = 42
    bot.tabs["@1"] = Tab(window_id="@1", topic="0 bash \u00b7 @1", screen_msg_id=77)
    client.update_res = {"result": "error", "msg": "temp"}

    with patch.object(Tmux, "list_windows", return_value=[]), patch.object(bot_mod.time, "monotonic", return_value=100.0):
        bot_mod.reconcile_once(bot)
    assert "@1" in bot.tabs and bot.tabs["@1"].closed
    assert len(client.updates) == 1

    with patch.object(Tmux, "list_windows", return_value=[]), patch.object(bot_mod.time, "monotonic", return_value=110.0):
        bot_mod.reconcile_once(bot)
    assert len(client.updates) == 1

    client.update_res = None
    with patch.object(Tmux, "list_windows", return_value=[]), patch.object(bot_mod.time, "monotonic", return_value=130.0):
        bot_mod.reconcile_once(bot)
    assert "@1" not in bot.tabs
    assert len(client.updates) == 2
    assert bot.resolve_topic("0 bash \u00b7 @2", None) is True


def test_close_command_on_last_window() -> None:
    bot, client = make_bot()
    bot.stream_id = 42
    tab = Tab(window_id="@9", topic="0 bash \u00b7 @9", screen_msg_id=None)
    bot.tabs["@9"] = tab
    client.update_res = {"result": "error", "msg": "transient"}

    with patch.object(Tmux, "kill_window", return_value=None), patch.object(bot_mod.time, "monotonic", return_value=200.0):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": "0 bash \u00b7 @9", "content": "!close", "id": 888})
    assert tab.closed and tab.screen_msg_id == 888
    assert "@9" in bot.tabs
    assert client.reactions[-1] == {"message_id": 888, "emoji_name": bot_mod.OK_REACTION}
    assert client.updates[-1]["message_id"] == 888

    client.update_res = None
    with patch.object(Tmux, "list_windows", return_value=None), patch.object(bot_mod.time, "monotonic", return_value=230.0):
        bot_mod.reconcile_once(bot)
    assert bot.tabs_unreachable is True
    assert "@9" not in bot.tabs


def test_edit_failure_fallback_and_throttle() -> None:
    bot, client = make_bot()
    tab = Tab(window_id="@1", topic="0 claude \u00b7 @1", screen_msg_id=10, last_state=State.WORKING)
    win = Window("@1", 0, "bash", "claude", State.FEEDBACK)

    bot.sync_screen(tab, win, "need input", now=10.0)
    assert len(client.sent) == 1
    assert "@**|9**" in client.sent[0]["content"]
    assert tab.screen_mentioned is True

    client.update_res = {"result": "error", "msg": "cannot edit"}
    bot.sync_screen(tab, win, "need input updated", now=20.0)
    assert len(client.sent) == 2
    assert "@**|9**" not in client.sent[1]["content"]
    assert tab.screen_mentioned is False

    client.update_res = {"result": "error", "code": "RATE_LIMIT_HIT", "msg": "slow down"}
    bot.sync_screen(tab, win, "more output", now=30.0)
    assert len(client.sent) == 2
    updates_after_fail = len(client.updates)

    bot.sync_screen(tab, win, "inside edit interval", now=31.0)
    assert len(client.updates) == updates_after_fail

    bot.sync_screen(tab, win, "after edit interval", now=33.0)
    assert len(client.updates) == updates_after_fail + 1

    client.update_res = None
    working_win = Window("@1", 0, "bash", "claude", State.WORKING)
    updates_before_working = len(client.updates)
    bot.sync_screen(tab, working_win, "running", now=34.0)
    assert tab.last_state is State.WORKING
    assert len(client.updates) == updates_before_working

    bot.sync_screen(tab, win, "need input again", now=34.5)
    assert len(client.sent) == 3
    assert "@**|9**" in client.sent[-1]["content"]
    assert tab.screen_mentioned is True


def test_fresh_screen_kept_on_failed_post() -> None:
    bot, client = make_bot()
    tab = Tab(window_id="@1", topic="0 bash \u00b7 @1", screen_msg_id=10, fresh_screen=True)
    win = Window("@1", 0, "bash", "", State.IDLE)

    client.send_res = {"result": "error", "msg": "fail"}
    bot.sync_screen(tab, win, "hi", now=10.0)
    assert tab.fresh_screen is True

    client.send_res = None
    bot.sync_screen(tab, win, "hi", now=12.0)
    assert tab.fresh_screen is False


def test_poll_events_generator_and_rate_limiter() -> None:
    bot, client = make_bot()
    bot.stream_id = 42
    client.events_res = {
        "result": "success",
        "events": [
            {"id": 15, "type": "message", "message": {"id": 1}},
            {"id": 16, "type": "message", "message": {"id": 2}},
        ],
    }
    gen = bot.poll_events()
    first = next(gen)
    assert first == {"id": 1}
    assert bot.last_event_id == 15
    second = next(gen)
    assert second == {"id": 2}
    assert bot.last_event_id == 16
    assert client.endpoint_calls[-1]["longpolling"] is False
    assert client.endpoint_calls[-1]["request"]["dont_block"] is True

    client.events_res = {"result": "error", "code": "BAD_EVENT_QUEUE_ID"}
    assert list(bot.poll_events()) == []
    assert len(client.register_calls) == 2

    bot.req_times.clear()
    with patch.object(bot_mod.time, "monotonic", return_value=100.0):
        for _ in range(bot_mod.MAX_REQS_PER_MIN):
            bot._record_req()
    win = Window("@1", 0, "bash", "", State.IDLE)
    fresh_tab = Tab(window_id="@1", topic="0 bash \u00b7 @1")
    edit_tab = Tab(window_id="@2", topic="1 bash \u00b7 @2", screen_msg_id=10, last_content="old", last_edit=0.0)
    bot.sync_screen(fresh_tab, win, "hi", now=100.0)
    bot.sync_screen(edit_tab, win, "new", now=100.0)
    assert client.sent == []
    assert client.updates == []

    bot.sync_screen(fresh_tab, win, "hi", now=161.0)
    assert len(client.sent) == 1


def test_command_dispatch_and_text_input() -> None:
    bot, client = make_bot()
    bot.stream_id = 42
    tab = Tab(window_id="@1", topic="0 bash \u00b7 @1", screen_msg_id=10)
    bot.tabs["@1"] = tab

    tab.fresh_screen = False
    bot_mod.on_message(bot, {"sender_id": 999, "subject": tab.topic, "content": "!help", "id": 1})
    assert client.sent == []
    assert client.reactions == []
    assert tab.fresh_screen is False

    tab.fresh_screen = False
    bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!help", "id": 2})
    assert client.sent[-1]["content"] == bot_mod.HELP_TEXT
    assert client.reactions[-1] == {"message_id": 2, "emoji_name": bot_mod.OK_REACTION}
    assert tab.fresh_screen is True

    tab.fresh_screen = False
    bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!keys", "id": 3})
    assert "usage: !keys" in client.sent[-1]["content"]
    assert client.reactions[-1] == {"message_id": 3, "emoji_name": bot_mod.FAIL_REACTION}
    assert tab.fresh_screen is True

    tmux_calls: list[tuple[str, ...]] = []

    def fake_ok(socket_name: str, *args: str) -> tuple[int, str, str]:
        tmux_calls.append((socket_name, *args))
        return 0, "", ""

    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_ok):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!keys C-c Enter", "id": 4})
    assert tmux_calls == [(bot_mod.TABS_SOCKET, "send-keys", "-t", "@1", "--", "C-c", "Enter")]
    assert client.reactions[-1] == {"message_id": 4, "emoji_name": bot_mod.OK_REACTION}
    assert tab.fresh_screen is True

    tmux_calls.clear()

    def fake_fail(socket_name: str, *args: str) -> tuple[int, str, str]:
        tmux_calls.append((socket_name, *args))
        return 1, "", "can't find pane"

    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_fail):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!keys C-c", "id": 5})
    assert tmux_calls == [(bot_mod.TABS_SOCKET, "send-keys", "-t", "@1", "--", "C-c")]
    assert client.reactions[-1] == {"message_id": 5, "emoji_name": bot_mod.FAIL_REACTION}
    assert tab.fresh_screen is False

    tab.fresh_screen = False
    bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!bogus", "id": 6})
    assert "unknown command: !bogus" in client.sent[-1]["content"]
    assert client.reactions[-1] == {"message_id": 6, "emoji_name": bot_mod.FAIL_REACTION}
    assert tab.fresh_screen is True

    tmux_calls.clear()

    def fake_new(socket_name: str, *args: str) -> tuple[int, str, str]:
        tmux_calls.append((socket_name, *args))
        if args[0] == "new-window":
            return 0, "@2\n", ""
        if args[0] == "list-windows":
            return 0, "@1\t0\tbash\t\t\n@2\t1\tzsh\t\t\n", ""
        return 0, "ok\n", ""

    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_new):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!new", "id": 7})
    assert (bot_mod.TABS_SOCKET, "new-window", "-d", "-P", "-F", "#{window_id}") in tmux_calls
    assert "@2" in bot.tabs
    assert "opened #**tabs-box>1 zsh \u00b7 @2**" in client.sent[-1]["content"]
    assert client.reactions[-1] == {"message_id": 7, "emoji_name": bot_mod.OK_REACTION}
    assert tab.fresh_screen is True

    def fake_new_fail(socket_name: str, *args: str) -> tuple[int, str, str]:
        tmux_calls.append((socket_name, *args))
        return 1, "@9\n", "can't find pane"

    tmux_calls.clear()
    with patch.object(Tmux, "_run", side_effect=fake_new_fail):
        assert Tmux.new_window() is None
    tmux_calls.clear()
    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_new_fail):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "!new", "id": 8})
    assert tmux_calls == [(bot_mod.TABS_SOCKET, "new-window", "-d", "-P", "-F", "#{window_id}")]
    assert client.reactions[-1] == {"message_id": 8, "emoji_name": bot_mod.FAIL_REACTION}
    assert tab.fresh_screen is False

    tmux_calls.clear()
    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_ok):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "hello\r\nworld\nagain\rend", "id": 9})
    assert tmux_calls == [
        (bot_mod.TABS_SOCKET, "send-keys", "-t", "@1", "-l", "--", "hello world again end"),
        (bot_mod.TABS_SOCKET, "send-keys", "-t", "@1", "Enter"),
    ]
    assert client.reactions[-1] == {"message_id": 9, "emoji_name": bot_mod.OK_REACTION}
    assert tab.fresh_screen is True

    tmux_calls.clear()
    tab.fresh_screen = False
    with patch.object(Tmux, "_run", side_effect=fake_fail):
        bot_mod.on_message(bot, {"sender_id": 9, "subject": tab.topic, "content": "hello", "id": 10})
    assert tmux_calls == [(bot_mod.TABS_SOCKET, "send-keys", "-t", "@1", "-l", "--", "hello")]
    assert client.reactions[-1] == {"message_id": 10, "emoji_name": bot_mod.FAIL_REACTION}
    assert tab.fresh_screen is False


def test_cli_flags() -> None:
    msg = ""
    with patch.object(Tmux, "_run") as run_mock:
        try:
            tyro.cli(bot_mod.main, args=["--start", "--stop"])
        except AssertionError as exc:
            msg = str(exc)
    assert "at most one" in msg, msg
    run_mock.assert_not_called()

    calls: list[tuple[str, ...]] = []

    def fake_start_new(socket_name: str, *args: str) -> tuple[int, str, str]:
        calls.append((socket_name, *args))
        return (1, "", "") if args[0] == "has-session" else (0, "", "")

    with patch.object(Tmux, "_run", side_effect=fake_start_new):
        tyro.cli(bot_mod.main, args=["--start"])
    assert calls == [
        (bot_mod.BOT_SOCKET, "has-session", "-t", bot_mod.BOT_SESSION),
        (bot_mod.BOT_SOCKET, "new-session", "-d", "-s", bot_mod.BOT_SESSION, "--", str(SCRIPT_PATH)),
    ]

    calls.clear()

    def fake_already_running(socket_name: str, *args: str) -> tuple[int, str, str]:
        calls.append((socket_name, *args))
        return 0, "", ""

    with patch.object(Tmux, "_run", side_effect=fake_already_running):
        tyro.cli(bot_mod.main, args=["--start"])
    assert calls == [(bot_mod.BOT_SOCKET, "has-session", "-t", bot_mod.BOT_SESSION)]

    calls.clear()
    with patch.object(Tmux, "_run", side_effect=fake_already_running):
        tyro.cli(bot_mod.main, args=["--stop"])
    assert calls == [
        (bot_mod.BOT_SOCKET, "has-session", "-t", bot_mod.BOT_SESSION),
        (bot_mod.BOT_SOCKET, "kill-session", "-t", bot_mod.BOT_SESSION),
    ]

    calls.clear()
    with patch.object(Tmux, "_run", side_effect=fake_start_new):
        tyro.cli(bot_mod.main, args=["--stop"])
    assert calls == [(bot_mod.BOT_SOCKET, "has-session", "-t", bot_mod.BOT_SESSION)]

    ran = {"called": False}
    with patch.object(bot_mod, "load_identity", return_value=(FakeClient(), 1, 9)), patch.object(bot_mod, "run_loop", side_effect=lambda bot: ran.__setitem__("called", True)):
        tyro.cli(bot_mod.main, args=[])
    assert ran["called"] is True


def main() -> None:
    tests = [
        test_topic_naming_and_parsing,
        test_screen_formatting,
        test_list_windows_parsing,
        test_owner_lookup_retry_and_missing_owner,
        test_ensure_stream_atomic_and_restart_reuse_max_id,
        test_rename_throttle_on_failure,
        test_resolve_on_close_with_retry,
        test_close_command_on_last_window,
        test_edit_failure_fallback_and_throttle,
        test_fresh_screen_kept_on_failed_post,
        test_poll_events_generator_and_rate_limiter,
        test_command_dispatch_and_text_input,
        test_cli_flags,
    ]
    for fn in tests:
        fn()
    print(f"zulip_bot tests passed ({len(tests)} tests)")


if __name__ == "__main__":
    main()
