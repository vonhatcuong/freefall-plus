"""A Live check must not certify an action using an obsolete screen."""

import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.config import Config
from freefall.live.agent import LiveAgent
from freefall.live.fake import FakeLiveBackend
from freefall.live.resolve import Resolver
from freefall.server.session import Session
from freefall.types import Frame


def setup_agent():
    s = Session(Config(provider="fake:scripted", decider="local", grounder="", live_provider="fake:fixture"))
    s.ring.push(Frame(b"old", 1, 1, 1.0))
    decider = SimpleNamespace(decide=AsyncMock(return_value=[SimpleNamespace(probability=0.9)]))
    return LiveAgent(s, FakeLiveBackend(), SimpleNamespace(stats={}), decider)


def test_timeout_never_submits_pre_action_frame():
    agent = setup_agent()
    agent.last_act_t = 1.0
    agent.s.ring.wait_for = AsyncMock(return_value=None)
    assert not asyncio.run(agent.tool_check())["ok"]
    agent.decider.decide.assert_not_awaited()
    assert agent.summary()["checks_rejected"] == 1


def test_hold_and_recovery_require_new_generation():
    agent = setup_agent()
    s = agent.s
    s.note_frames_held("secure input")
    assert not asyncio.run(agent.tool_check())["ok"]
    s.note_frames_held(None)
    assert not asyncio.run(agent.tool_check())["ok"]
    agent.decider.decide.assert_not_awaited()
    fresh = s.ring.push(Frame(b"new", 1, 1, 2.0, meta={"hold_generation": s._frame_generation}))
    agent.last_act_t = 1.5
    assert asyncio.run(agent.tool_check())["answer"] == "yes"
    assert agent.decider.decide.await_args.kwargs["images"] == [fresh]


def test_stop_blocks_an_old_screen():
    agent = setup_agent()
    agent.s.fresh_after = 1.0
    assert not asyncio.run(agent.tool_check())["ok"]
    agent.decider.decide.assert_not_awaited()


def test_discard_answer_if_action_or_hold_intervenes():
    for change in ("act", "hold"):
        agent = setup_agent()

        async def decide(*args, change=change, agent=agent, **kwargs):
            if change == "act":
                agent.last_act_t = 2.0
            else:
                agent.s.note_frames_held("secure input")
                agent.s.note_frames_held(None)
            return [SimpleNamespace(probability=1.0)]

        agent.decider.decide = decide
        result = asyncio.run(agent.tool_check())
        assert not result["ok"] and "answer" not in result
        assert agent.metrics.decisions == 1


def test_grounding_rejects_held_frames_and_late_coordinates_then_recovers():
    s = setup_agent().s

    async def locate(target, frame):
        s.note_frames_held("private screen")
        s.note_frames_held(None)
        return (4, 5)

    grounder = SimpleNamespace(name="fake", locate=AsyncMock(side_effect=locate))
    resolver = Resolver(None, grounder, s.ring.newest, frame_ready=s.frame_ready)
    assert asyncio.run(resolver.find("Save")) is None  # invalidated in flight
    assert asyncio.run(resolver.find("Save")) is None  # still waiting for recovery
    grounder.locate.assert_awaited_once()
    s.ring.push(Frame(b"new", 10, 10, 2.0, meta={"hold_generation": s._frame_generation}))
    grounder.locate = AsyncMock(return_value=(4, 5))
    assert asyncio.run(resolver.find("Save")).via == "grounder:fake"
    assert resolver.stats["miss"] == 2
