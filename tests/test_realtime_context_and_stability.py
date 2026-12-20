"""Tests for Live reconnect resilience, Live->Planner context handoff, and browser tab reuse."""

from __future__ import annotations

import asyncio
import json

import pytest
from websockets.exceptions import ConnectionClosedError
from websockets.frames import Close

from freefall.brain.prompt import system_prompt
from freefall.config import Config
from freefall.live.agent import LIVE_PROMPT, LiveAgent
from freefall.providers.base import ProviderError
from freefall.providers.gemini_live import GeminiLiveSession, LiveSessionConfig


class _FlakyWS:
    def __init__(self, script):
        self._script = list(script)
        self.sent = []

    async def send(self, data):
        self.sent.append(json.loads(data))

    async def recv(self):
        item = self._script.pop(0)
        if isinstance(item, BaseException):
            raise item
        return json.dumps(item)


def test_gemini_live_recv_message_recovers_from_transient_drop_without_handle(monkeypatch):
    """A 1006/1011 drop before any resumption handle arrives should reconnect cleanly."""
    sockets = [
        _FlakyWS([ConnectionClosedError(Close(1011, "keepalive ping timeout"), None)]),
        _FlakyWS([{"serverContent": {"turnComplete": True}}]),
    ]
    connect_calls = 0

    session = GeminiLiveSession(model="gemini-4-live", api_key="test-key", config=LiveSessionConfig())
    session._ws = sockets[0]

    async def fake_connect(timing=None):
        nonlocal connect_calls
        connect_calls += 1
        session._closed = False
        session._ws = sockets[1]

    monkeypatch.setattr(session, "connect", fake_connect)
    monkeypatch.setattr("freefall.providers.gemini_live._RECONNECT_BACKOFFS_S", (0.0, 0.0, 0.0))

    msg = asyncio.run(session.recv_message())
    assert msg == {"serverContent": {"turnComplete": True}}
    assert connect_calls == 1
    assert session.state.reconnect_count == 1


def test_gemini_live_recv_message_does_not_loop_on_fatal_1007(monkeypatch):
    session = GeminiLiveSession(model="gemini-4-live", api_key="test-key", config=LiveSessionConfig())
    session._ws = _FlakyWS([ConnectionClosedError(Close(1007, "invalid argument"), None)])
    monkeypatch.setattr("freefall.providers.gemini_live._RECONNECT_BACKOFFS_S", (0.0,))

    with pytest.raises(ProviderError, match="code=1007"):
        asyncio.run(session.recv_message())


def test_live_delegate_passes_recent_conversation_context():
    captured = {}

    class _StubSession:
        cfg = Config()
        job = None

        class _Tasks:
            def get(self, tid):
                return type("T", (), {"id": tid, "title": "t", "status": "active"})()

        tasks = _Tasks()

        def describe_mcp(self, t):
            return {"task_id": t.id, "title": t.title, "state": "done", "notes": [], "outcome": "completed"}

        async def start(self, text, user=False, extra_hints=None, **kw):
            captured["text"] = text
            captured["extra_hints"] = list(extra_hints or [])
            return {"task_id": 7, "state": "active"}

    class _StubBackend:
        name = "fake:live"
        model = "fake"

        async def send_text(self, text):
            pass

    agent = LiveAgent(_StubSession(), _StubBackend(), resolver=None, decider=None)
    agent.trace.extend(
        [
            {"t": 1.0, "user": "Mở YouTube trên Chrome"},
            {"t": 2.0, "agent": "Đã mở YouTube"},
            {"t": 5.0, "user": "Xem lịch sử video rồi tóm tắt giúp tôi"},
        ]
    )

    res = asyncio.run(agent.tool_task("delegate", "Summarize YouTube Watch History"))
    assert res["ok"] is True
    assert captured["text"] == "Summarize YouTube Watch History"
    joined = "\n".join(captured["extra_hints"])
    assert "Mở YouTube trên Chrome" in joined
    assert "Xem lịch sử video" in joined


def test_prompts_encourage_reusing_existing_browser_tab_and_no_wait_loops():
    planner = system_prompt(app_client=True, platform="macos").lower()
    assert "existing tab" in planner or "current tab" in planner
    assert "cmd+l" in planner
    assert "never repeat the same open" in planner

    live = LIVE_PROMPT.lower()
    assert "current tab" in live or "existing tab" in live
    assert "cmd+l" in live or "existing browser" in live
