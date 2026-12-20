"""Offline Live scheduler latency from voiced PCM to a pending screen update.

Use the same command in both checkouts. A synthetic backend with a 50 ms
minimum gap isolates wake-up overhead from real providers' longer rate limits.
The idle delay is 3 seconds. A new screen waits until speech starts at a
different offset on each trial. No network, screen capture or OS input.
"""

import argparse
import asyncio
import json
import statistics
import time
from io import BytesIO
from types import SimpleNamespace

from PIL import Image

from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.live.agent import LiveAgent
from freefall.live.fake import FakeLiveBackend
from freefall.types import Frame


def jpeg(color):
    buf = BytesIO()
    Image.new("RGB", (1280, 720), color).save(buf, "JPEG")
    return buf.getvalue()


async def measure(runs: int) -> dict:
    if runs < 2:
        raise ValueError("at least two trials are required")
    black, white = jpeg("black"), jpeg("white")
    samples = []
    for i in range(runs):
        clock, ring = SessionClock(), FrameRing()
        s = SimpleNamespace(clock=clock, ring=ring, live=None)
        backend = FakeLiveBackend()
        backend.max_fps = 20
        sent = asyncio.Queue()

        async def send(frame, note="", sent=sent):
            sent.put_nowait((frame.seq, time.perf_counter()))
            return True

        backend.send_frame = send
        agent = s.live = LiveAgent(s, backend, None, None)
        ring.push(Frame(black, 1280, 720, clock.now()))
        await agent.start()
        try:
            async with asyncio.timeout(4):
                first, _ = await sent.get()
                ring.push(Frame(white, 1280, 720, clock.now()))
                await asyncio.sleep(0.11 + (i * 37 % 100) / 1000)
                if not sent.empty():
                    raise RuntimeError("screen sent before speech")
                start = time.perf_counter()
                agent.feed_audio(b"\x00\x40" * 480)
                second, end = await sent.get()
                if (first, second) != (1, 2):
                    raise RuntimeError("unexpected screen sequence")
                samples.append(round((end - start) * 1000, 2))
        finally:
            await agent.close()
    return {
        "trials": runs,
        "median_ms": round(statistics.median(samples), 2),
        "p95_ms": round(statistics.quantiles(samples, n=100, method="inclusive")[94], 2),
        "samples_ms": samples,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=30)
    print(json.dumps(asyncio.run(measure(parser.parse_args().runs)), indent=2))
