"""macOS Gemini Live audio probe. Uses only synthesized speech, no mic or OS actions."""

import asyncio
import json
import os
import tempfile
import time
from pathlib import Path

from freefall.bench_live import make_wav, read_wav, voiced_span
from freefall.live.gemini import GeminiLiveBackend


async def run(directory):
    def speech(text, name):
        pcm, rate = read_wav(make_wav(text, directory / name))
        start, end = voiced_span(pcm, rate)
        return pcm[2 * round(start * rate) : 2 * round(end * rate)], rate

    request, rate = speech("Please count from one to fifty slowly, one number at a time.", "count.wav")
    stop, _ = speech("Stop counting. Just say okay.", "stop.wav")
    backend = GeminiLiveBackend(api_key=os.environ["GEMINI_API_KEY"], model="gemini-4-live")
    result = {"model": backend.model}
    started = time.monotonic()
    first = interrupt = None

    async def receive():
        nonlocal first
        async for event in backend.events():
            now = time.monotonic()
            if event.kind == "audio_out" and first is None:
                first = now
                result["speech_end_to_first_audio_ms"] = round((now - speech_end) * 1000)
            if event.kind == "interrupted" and interrupt is not None:
                result["barge_in_to_server_interrupt_ms"] = round((now - interrupt) * 1000)
                return
            if event.kind in ("error", "closed"):
                result["error"] = event.kind
                return
            if event.kind == "turn_complete" and first:
                result["turn_ended_without_interrupt"] = True
                return

    try:
        async with asyncio.timeout(25):
            await backend.connect("Answer in spoken English. Follow the spoken request.", [])
            result["connect_ms"] = round((time.monotonic() - started) * 1000)
            begin = time.monotonic()
            speech_end = begin + len(request) / (2 * rate)
            receiver = asyncio.create_task(receive())
            chunk = 2 * round(0.04 * rate)
            try:
                for i in range(500):
                    if receiver.done():
                        await receiver
                        break
                    if first and time.monotonic() - first >= 0.35 and interrupt is None:
                        interrupt = time.monotonic()
                        result["barge_in_sent"] = True
                        request = stop
                        offset = i
                    if interrupt is None:
                        offset = 0
                    j = (i - offset) * chunk
                    await backend.send_audio(request[j : j + chunk].ljust(chunk, b"\0"), rate)
                    await asyncio.sleep(max(0, begin + (i + 1) * 0.04 - time.monotonic()))
                else:
                    result["timeout"] = True
            finally:
                receiver.cancel()
                await asyncio.gather(receiver, return_exceptions=True)
    except Exception as exc:
        result["error"] = type(exc).__name__
    finally:
        await backend.close()
    return result


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        print(json.dumps(asyncio.run(run(Path(tmp))), indent=2))
