"""Regression coverage for Live handing work to Gemini Computer Use."""

import asyncio
from unittest.mock import AsyncMock

import pytest
from test_mcp_task_outcome import finish, with_session

from freefall.live.agent import LiveAgent
from freefall.live.fake import FakeLiveBackend
from freefall.providers import gemini_computer_use as cu
from freefall.providers.base import Message, ProviderError


@pytest.mark.parametrize(
    "status,expected",
    [("asked", "needs_input"), ("done", "completed"), ("unverified", "stopped")],
)
def test_live_delegate_note_and_status_preserve_result(status, expected):
    async def run(session):
        backend = FakeLiveBackend()
        backend.send_text = AsyncMock()
        agent = LiveAgent(session, backend, None, None)
        task = session.tasks.add("Find an item", activate=True)
        session.current = task.id
        await finish(session, task, status, "Which item?")
        await agent._watch_delegate(task.id)
        note = backend.send_text.await_args.args[0]
        reported = (await agent.tool_task("status"))["tasks"][0]
        assert expected in note and reported["outcome"] == expected
        if status != "done":
            assert reported["state"] != "done" and "Do not claim success" in note

    with_session(run)


def stream_part(monkeypatch, part, *, planning=True):
    async def events(*args, payload, **kwargs):
        assert ("functionDeclarations" in payload["tools"][-1]) == planning
        yield {"candidates": [{"content": {"parts": [part]}}]}

    monkeypatch.setattr(cu, "sse_json", events)

    async def run():
        provider = cu.GeminiComputerUseProvider(api_key="test")
        stream = provider.stream_plan if planning else provider.stream
        return "".join([s async for s in stream([Message("user", "search")], images=[], max_tokens=500)])

    return asyncio.run(run())


def test_explicit_plan_preserves_ax_commands_and_ordinary_text_is_never_executed(monkeypatch):
    lines = ['type #2 "JEV"', "press #3"]
    call = {"functionCall": {"name": "freefall_plan", "args": {"lines": lines}}}
    assert stream_part(monkeypatch, call) == "\n".join(lines) + "\n"
    assert stream_part(monkeypatch, {"text": "press #3"}, planning=False) == 'say "press #3"\n'
    with pytest.raises(ProviderError):
        stream_part(monkeypatch, {"text": "press #3"})
    assert stream_part(monkeypatch, call, planning=False).startswith('say "Unsupported')


@pytest.mark.parametrize(
    "args",
    [
        {"lines": ["press #3\npress #4"]},
        {"lines": []},
        {"lines": "press #3"},
        {"lines": [False]},
        {"lines": ["press #3"], "safety_decision": {"decision": "blocked"}},
        {"lines": ["press #3"], "safety_decision": {"decision": "require_confirmation"}},
    ],
)
def test_restricted_or_invalid_plan_never_becomes_a_command(monkeypatch, args):
    with pytest.raises(ProviderError):
        stream_part(monkeypatch, {"functionCall": {"name": "freefall_plan", "args": args}})


def test_native_safety_refusal_stops_the_plan(monkeypatch):
    blocked = {"x": 10, "y": 10, "safety_decision": {"decision": "blocked"}}
    with pytest.raises(ProviderError, match="blocked"):
        stream_part(monkeypatch, {"functionCall": {"name": "click_at", "args": blocked}})
