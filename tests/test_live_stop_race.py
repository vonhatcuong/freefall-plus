"""Late Live provider work cannot dispatch after stop detaches the agent."""

import asyncio
from unittest.mock import AsyncMock

from freefall.live.base import LiveEvent

from test_live import local_session


def test_late_tool_call_during_stop_is_refused_without_dispatch():
    async def run():
        s, _ = local_session()
        await s.live_start()
        agent = s.live
        try:
            # This is the cancellation window in Session.stop: the provider
            # event was already queued, but the old agent is still attached.
            s.stopping = True
            await agent._on_event(LiveEvent("tool_call", call_id="late", name="act", args={"lines": ["press tab"]}))
            assert agent.tasks == set()
            assert agent.backend.results == [("act", {"ok": False, "error": "stopped by the user"})]
            assert not s.acted
        finally:
            s.stopping = False
            await s.close()

    asyncio.run(run())


def test_cancelled_old_agent_cannot_dispatch_if_its_tool_continues():
    async def run():
        s, _ = local_session()
        await s.live_start()
        agent = s.live
        dispatched = AsyncMock(return_value=["press tab (ok)"])
        s.live_act = dispatched
        try:
            await s.live_stop()
            result = await agent.tool_act(["press tab"])
            assert result == {"ok": False, "done": [], "error": "stopped by the user"}
            dispatched.assert_not_awaited()
        finally:
            await s.close()

    asyncio.run(run())


def test_swallowed_cancellation_cannot_dispatch_after_stop_or_barge_in():
    async def run(barged):
        s, _ = local_session()
        await s.live_start()
        agent = s.live
        dispatched = AsyncMock(return_value=["press tab (ok)"])
        s.live_act = dispatched
        entered = asyncio.Event()
        released = asyncio.Event()

        async def swallow_cancel(line):
            entered.set()
            try:
                await released.wait()
            except asyncio.CancelledError:
                # Model a provider/helper that incorrectly turns cancellation
                # into a normal return; the agent must still fail closed.
                pass
            return line, None

        agent._resolve_line = swallow_cancel
        try:
            await agent._on_event(LiveEvent("tool_call", call_id="c1", name="act", args={"lines": ["press tab"]}))
            (tool,) = agent.tasks
            await asyncio.wait_for(entered.wait(), timeout=2)
            if barged:
                await agent._barge_in()
            else:
                s.stopping = True
                agent.cancel_tools()
            await asyncio.wait_for(asyncio.gather(tool, return_exceptions=True), timeout=2)
            dispatched.assert_not_awaited()
            # Cancellation is local to the old call: a subsequent request is
            # still allowed once stop/barge-in has finished.
            agent._resolve_line = AsyncMock(return_value=("press tab", None))
            s.stopping = False
            await agent._on_event(LiveEvent("tool_call", call_id="c2", name="act", args={"lines": ["press tab"]}))
            await asyncio.gather(*list(agent.tasks), return_exceptions=True)
            dispatched.assert_awaited_once_with(["press tab"])
        finally:
            s.stopping = False
            await s.close()

    asyncio.run(run(False))
    asyncio.run(run(True))
