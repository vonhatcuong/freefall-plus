"""Read-only Freefall Guide smoke tests on public text fetched at run time.

The real provider sees only a local rendering of public text. No desktop frames,
browser profile, generated URLs, microphone or OS input. Check translations by
reading the answers, not just the coarse automated checks. Run from repo root.
"""

import argparse
import asyncio
import html
import io
import json
import re
import textwrap
import time
from pathlib import Path

import httpx
from PIL import Image, ImageDraw, ImageFont

from freefall.act.executor import Executor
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

IANA = "https://www.iana.org/help/example-domains"
BOOKS = "https://openlibrary.org/search.json?q=the+little+prince&limit=3&fields=title,author_name"


def render(url, lines):
    image = Image.new("RGB", (1100, 720), "white")
    draw = ImageDraw.Draw(image)
    font = ImageFont.truetype("/System/Library/Fonts/Supplemental/Arial.ttf", 23)
    y = 32
    for paragraph in [url, *lines]:
        for line in textwrap.wrap(paragraph, width=79):
            if y > 690:
                raise ValueError("Fixture overflows the viewport")
            draw.text((35, y), line, font=font, fill="#172d42")
            y += 34
        y += 18
    buf = io.BytesIO()
    image.save(buf, "JPEG", quality=90)
    return buf.getvalue()


def extract(url, response):
    if url == BOOKS:
        return ["The Little Prince | Search results"] + [
            f"{i}. {book['title']} | {', '.join(book['author_name'][:2])}"
            for i, book in enumerate(response.json()["docs"], 1)
        ]
    paragraph = re.search(r"<p[^>]*>(.*?)</p>", response.text, re.S)[1]
    links = re.findall(r'<a href="/go/rfc(\d+)">([^<]+)</a>', response.text)
    return [
        "Example Domains",
        html.unescape(re.sub("<[^>]+>", "", paragraph)),
        *[f"RFC {number} - {name}" for number, name in links],
    ]


async def run(provider, image, task):
    clock, ring, decider = SessionClock(), FrameRing(), LocalDecider()
    backend = DryRunBackend()
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=Executor(backend, clock),
        gate=SafetyGate(decider, platform="macos"),
        clock=clock,
        printer=lambda _: None,
        config=BrainConfig(
            platform="macos", app_client=True, guide=True, dry_run=True, language="vi", max_turns=2, draw=False
        ),
    )
    ring.push(Frame(image, 1100, 720, clock.now()))
    start = time.monotonic()
    result = await brain.run(task)
    if backend.posted:
        raise RuntimeError("Unexpected input event")
    return dict(
        answer=" ".join(brain.said) or result.summary,
        status=result.status,
        planner_ms=round((time.monotonic() - start) * 1000),
        turns=result.turns,
        os_events=0,
    )


CASES = [
    ("search", BOOKS, "Kết quả đầu tiên có tên gì và tác giả là ai? Chỉ đọc đúng trên trang."),
    (
        "translate",
        IANA,
        "Dịch nguyên đoạn văn chính gồm ba câu trên trang này sang tiếng Việt. Không dịch các liên kết.",
    ),
    ("extract", IANA, "Tên tài liệu nào ứng với RFC 2606? Trả lời cả số RFC và tên tiếng Anh như trên trang."),
    ("absent", IANA, "Trang đang hiển thị có giá bán tên miền không? Nếu không thấy thì nói rõ, không đoán."),
]


async def main(args):
    data = {
        "provider": args.provider,
        "mode": "guide",
        "input": "Public GET, locally rendered text. No browser control.",
        "runs": [],
    }
    provider = get_provider(args.provider, Config(codex_effort="medium", thinking_level="low"))
    try:
        async with httpx.AsyncClient(timeout=15) as client:
            for name, url, task in CASES:
                row = dict(name=name, url=url, task=task)
                try:
                    start = time.monotonic()
                    response = await client.get(url)
                    response.raise_for_status()
                    row["fetch_ms"] = round((time.monotonic() - start) * 1000)
                    image = render(url, extract(url, response))
                    row.update(await run(provider, image, task))
                except Exception as exc:
                    row["error"] = type(exc).__name__
                print(name, row.get("status"), row.get("planner_ms"), row.get("error"), flush=True)
                data["runs"].append(row)
                args.out.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    finally:
        await close_all()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", required=True)
    parser.add_argument("--out", type=Path, required=True)
    asyncio.run(main(parser.parse_args()))
