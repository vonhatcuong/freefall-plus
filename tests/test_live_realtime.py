"""Offline Live scheduling, recovery and isolation from slow image processing."""

import asyncio
import threading
from unittest.mock import AsyncMock

import pytest
from test_live import local_session
from test_live_burst import screen

from freefall.capture.ring import FrameRing
from freefall.live.agent import LiveAgent
from freefall.live.fake import FakeLiveBackend
from freefall.types import Frame


def test_wait_newest_handles_sequence_restart_and_ignores_old_history():
    async def run():
        ring = FrameRing()
        ring.push(Frame(b"old", 1, 1, 1), seq=23)
        seen = ring.push(Frame(b"seen", 1, 1, 2), seq=24)
        assert await ring.wait_for(lambda f: f is not seen, timeout=0, newest_only=True) is None
        # Ordinary callers still search history.
        assert (await ring.wait_for(lambda f: f is not seen, timeout=0)).seq == 23
        restart = ring.push(Frame(b"restart", 1, 1, 3), seq=1)
        assert await ring.wait_for(lambda f: f is not seen, timeout=0, newest_only=True) is restart

    asyncio.run(run())


def test_live_wakes_on_speech_coalesces_frames_and_rebases_a_reconnect():
    async def run():
        s, _ = local_session()
        backend = FakeLiveBackend()
        backend.max_fps = 100
        sent = asyncio.Queue()

        async def send(frame, note=""):
            sent.put_nowait(frame)
            return True

        backend.send_frame = send
        agent = LiveAgent(s, backend, None, None, idle_gap_s=30)
        await agent.start()
        try:
            async with asyncio.timeout(2):
                await sent.get()
                s.ring.push(Frame(screen(0), 64, 40, 1), seq=90)
                await asyncio.sleep(0)
                latest = s.ring.push(Frame(screen(1), 64, 40, 2), seq=91)
                agent.feed_audio(b"\x00\x40" * 480)
                assert await sent.get() is latest
                backend.reconnects += 1
                recovered = s.ring.push(Frame(latest.jpeg, 64, 40, 3), seq=1)
                assert await sent.get() is recovered
                assert sent.empty()
        finally:
            await agent.close()

    asyncio.run(run())


@pytest.mark.parametrize("invalidate", ["hold", "stop", "action", "reconnect"])
def test_audio_keeps_flowing_and_stale_image_work_is_discarded(monkeypatch, invalidate):
    async def run():
        s, _ = local_session()
        backend = FakeLiveBackend()
        entered, audio = asyncio.Event(), asyncio.Event()
        release = threading.Event()
        loop = asyncio.get_running_loop()

        def slow_diff(prev, cur):
            loop.call_soon_threadsafe(entered.set)
            assert release.wait(2)
            return 1.0, (0, 0, cur.width, cur.height)

        async def send_audio(*args):
            audio.set()

        monkeypatch.setattr("freefall.live.agent.diff_box", slow_diff)
        backend.send_audio = send_audio
        agent = LiveAgent(s, backend, None, None)
        await agent.start()
        try:
            async with asyncio.timeout(2):
                await entered.wait()
                agent.feed_audio(b"\x00\x40" * 480)
                await audio.wait()
                if invalidate == "hold":
                    s.note_frames_held("secure field")
                    s.note_frames_held(None)
                elif invalidate == "stop":
                    agent.cancel_tools()
                elif invalidate == "action":
                    agent.last_act_t = s.clock.now()
                else:
                    backend.reconnects += 1
                release.set()
                while not agent.metrics.frames_skipped:
                    await asyncio.sleep(0)
                assert backend.frames_sent == 0
        finally:
            release.set()
            await agent.close()

    asyncio.run(run())


@pytest.mark.parametrize("method", ["send_frame", "send_audio"])
def test_failed_media_pump_closes_only_its_own_live_session(monkeypatch, method):
    async def run():
        s, _ = local_session()
        s.emit = AsyncMock()
        monkeypatch.setattr(FakeLiveBackend, method, AsyncMock(side_effect=ConnectionError("private provider detail")))
        await s.live_start()
        agent = s.live
        try:
            agent.feed_audio(b"\0\0" * 480)
            async with asyncio.timeout(2):
                await asyncio.gather(*agent.loops, return_exceptions=True)
            assert s.live is None
            assert agent.closed
            states = [c.kwargs for c in s.emit.await_args_list if c.args[0] == "live.state"]
            assert [state["on"] for state in states] == [True, False]
            assert "private provider detail" not in str(states)
        finally:
            await s.close()

    asyncio.run(run())


def test_stop_flushes_unsent_speech_and_allows_a_new_utterance():
    async def run():
        s, _ = local_session()
        await s.live_start()
        agent = s.live
        entered, release, done = asyncio.Event(), asyncio.Event(), asyncio.Event()
        sent = []

        async def send(pcm, rate):
            sent.append(pcm)
            entered.set()
            await release.wait()
            if len(sent) == 2:
                done.set()

        agent.backend.send_audio = send
        try:
            async with asyncio.timeout(2):
                agent.feed_audio(b"a" * 960)
                await entered.wait()
                agent.feed_audio(b"b" * 960)
                await s.stop()
                agent.feed_audio(b"c" * 960)
                release.set()
                await done.wait()
                assert sent == [b"a" * 960, b"c" * 960]
                assert agent.summary()["audio_discarded_s"] == 0.02
        finally:
            await s.close()

    asyncio.run(run())


def test_idle_heartbeat_refreshes_without_exceeding_rate_or_sending_stale_frame():
    async def run():
        s, _ = local_session()
        backend = FakeLiveBackend()
        backend.max_fps = 100
        sent = asyncio.Queue()

        async def send(frame, note=""):
            sent.put_nowait(frame)
            return True

        backend.send_frame = send
        agent = LiveAgent(s, backend, None, None, idle_gap_s=0)
        await agent.start()
        try:
            async with asyncio.timeout(2):
                first = await sent.get()
                backend.idle_s = 70
                s.fresh_after = 2
                s.ring.push(Frame(first.jpeg, first.width, first.height, 1))
                while not agent.metrics.frames_skipped:
                    await asyncio.sleep(0)
                fresh = s.ring.push(Frame(first.jpeg, first.width, first.height, 3))
                assert await sent.get() is fresh
                assert agent.metrics.keepalives_sent == 1
        finally:
            await agent.close()

    asyncio.run(run())
