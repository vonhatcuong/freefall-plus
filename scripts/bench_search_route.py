"""Real planner on synthetic screens. No capture, microphone, or OS input.

Run with the same installed provider before and after a routing change. The
clock starts at typed request submission. The simulator never follows URLs.
"""

import argparse
import asyncio
import io
import json
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from PIL import Image, ImageDraw, ImageFont

from freefall.act.executor import ExecResult, Executor
from freefall.act.quartz import DryRunBackend
from freefall.brain import Brain, BrainConfig
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.config import Config
from freefall.decide.local import LocalDecider
from freefall.providers import get_provider
from freefall.providers.chatgpt import close_all
from freefall.safety.gate import SafetyGate
from freefall.types import Frame

TASK = "Mở YouTube, tìm nhạc Lofi và phát video thứ hai."


def screen(lines):
    image = Image.new("RGB", (1024, 720), "white")
    draw = ImageDraw.Draw(image)
    font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial.ttf", 22)
    for i, line in enumerate(lines):
        y = 30 + i * 128
        draw.rectangle((32, y - 12, 964, y + 60), fill="#eef1f4")
        draw.text((60, y), line, font=font, fill="black")
    buf = io.BytesIO()
    image.save(buf, "JPEG")
    return buf.getvalue()


async def trial(spec):
    pages = [
        screen(["Finder     File    Edit    View", "Desktop"]),
        screen(
            [
                "Chrome    youtube.com/results?search_query=nh%E1%BA%A1c+Lofi",
                "YouTube     nhạc Lofi",
                "[ 32:20 ] Morning Lofi - Channel A",
                "[ 54:00 ] Night Lofi - Channel B",
                "[ 40:10 ] Chill beats",
            ]
        ),
        screen(["Chrome    youtube.com/watch", "YouTube", "Night Lofi - Channel B", "Playing   ||   0:05 / 54:00"]),
    ]
    clock, ring, decider = SessionClock(), FrameRing(), LocalDecider()
    provider = get_provider(spec, Config(codex_effort="medium", thinking_level="low"))
    actions = []

    class Simulator(Executor):
        page = 0

        async def execute(self, cmd, frame):
            now = clock.now()
            actions.append([cmd.verb, round(now * 1000)])
            if cmd.verb == "open" and self.page == 0:
                url = urlsplit(cmd.args["text"])
                q = parse_qs(url.query).get("search_query", [""])[0]
                if (url.scheme, url.netloc, url.path, q.casefold()) == (
                    "https",
                    "www.youtube.com",
                    "/results",
                    "nhạc lofi",
                ):
                    self.page = 1
                else:
                    self.killswitch.trigger("unexpected destination or query")
            elif cmd.verb == "click" and self.page == 1 and 32 <= cmd.args["x"] <= 964 and 402 <= cmd.args["y"] <= 474:
                self.page = 2
            elif cmd.verb not in ("done", "say", "note"):
                self.killswitch.trigger("unsupported action or missed result")
            ring.push(Frame(pages[self.page], 1024, 720, clock.now()))
            return ExecResult(cmd, posted_t=now)

    sink = Simulator(DryRunBackend(), clock)
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=sink,
        gate=SafetyGate(decider, platform="macos"),
        clock=clock,
        killswitch=sink.killswitch,
        printer=lambda _: None,
        config=BrainConfig(
            platform="macos", app_client=True, direct_request=True, dry_run=False, language="vi", max_turns=5
        ),
    )
    brain.frontmost_app = lambda: "Finder" if not sink.page else "Google Chrome"
    ring.push(Frame(pages[0], 1024, 720, clock.now()))
    result = await brain.run(TASK)
    return dict(
        ok=sink.page == 2 and result.status == "done",
        status=result.status,
        actions_ms=actions,
        elapsed_ms=round(clock.now() * 1000),
        turns=result.turns,
        error=result.error,
    )


async def main(args):
    data = dict(provider=args.provider, task=TASK, decider="local", simulated_screens=True, trials=[])
    try:
        for _ in range(args.runs):
            result = await trial(args.provider)
            print(result, flush=True)
            data["trials"].append(result)
            args.out.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    finally:
        await close_all()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", required=True)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--out", required=True, type=Path)
    asyncio.run(main(parser.parse_args()))
