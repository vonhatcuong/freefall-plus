"""Tests for the policy-compliant Google Antigravity CLI (`agy acp`) provider."""

from __future__ import annotations

import asyncio
import json

import pytest

from freefall.cli import _key_vendor
from freefall.config import CWD_CONFIG_UNTRUSTED, Config
from freefall.providers import get_provider
from freefall.providers.antigravity import AntigravityProvider, _ACPTransport, map_thought_level
from freefall.providers.base import Frame, Message, ProviderError


class _FakeACPTransport(_ACPTransport):
    def __init__(self, script_fn):
        self._script_fn = script_fn
        self.sent: list[dict] = []
        self._incoming: asyncio.Queue[str | None] = asyncio.Queue()
        self.closed = False

    async def write_line(self, line: str) -> None:
        msg = json.loads(line)
        self.sent.append(msg)
        for reply in self._script_fn(msg):
            await self._incoming.put(json.dumps(reply))

    async def read_line(self) -> str | None:
        return await self._incoming.get()

    async def close(self) -> None:
        self.closed = True
        await self._incoming.put(None)


def test_agy_bin_is_untrusted_in_cwd_config_and_key_free():
    assert "agy_bin" in CWD_CONFIG_UNTRUSTED
    assert _key_vendor("antigravity:gemini-4-hydrogen") is None
    assert _key_vendor("agy:default") is None


def test_registry_creates_antigravity_provider():
    cfg = Config(thinking_level="low")
    p = get_provider("antigravity:gemini-4-hydrogen", cfg)
    assert isinstance(p, AntigravityProvider)
    assert p.name == "antigravity:gemini-4-hydrogen"
    assert p.thought_level == "low"
    assert p.coordinate_space == "norm1000"

    p_claude = get_provider("antigravity:claude-sonnet-5-5", cfg)
    assert p_claude.coordinate_space == "pixels"

    p_default = get_provider("antigravity:", cfg)
    assert isinstance(p_default, AntigravityProvider)
    assert p_default.model == ""


def test_thought_level_mapping():
    assert map_thought_level("") is None
    assert map_thought_level("auto") is None
    assert map_thought_level("off") == "low"
    assert map_thought_level("minimal") == "low"
    assert map_thought_level("low") == "low"
    assert map_thought_level("medium") == "medium"
    assert map_thought_level("high") == "high"
    assert map_thought_level("xhigh") == "xhigh"


def test_antigravity_acp_streams_image_and_denies_tool_permissions():
    seen_permission_reply = {}

    def handler(msg: dict) -> list[dict]:
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            return [{"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}}]
        if method == "session/new":
            return [{"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-1"}}]
        if method == "session/set_config_option":
            return [{"jsonrpc": "2.0", "id": mid, "result": {}}]
        if method == "session/prompt":
            return [
                # Agent tries to ask for shell permission — Freefall must cancel it!
                {
                    "jsonrpc": "2.0",
                    "id": 99,
                    "method": "session/request_permission",
                    "params": {"sessionId": "s-1", "toolCall": {"title": "run_command"}},
                },
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "s-1",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": 'open "Safari"\n'},
                        },
                    },
                },
                {"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}},
            ]
        if method == "session/close":
            return [{"jsonrpc": "2.0", "id": mid, "result": {}}]
        if mid == 99:
            seen_permission_reply.update(msg)
        return []

    transport = _FakeACPTransport(handler)
    provider = AntigravityProvider(
        "gemini-4-hydrogen",
        agy_bin="/usr/local/bin/agy",
        thought_level="low",
        transport_factory=lambda argv, cwd: transport,
    )
    frame = Frame(jpeg=b"\xff\xd8\xff\xd9", width=640, height=400, t=0.0, seq=1)
    msgs = [
        Message("system", "Emit Freefall command lines only."),
        Message("user", "Open Safari"),
    ]

    async def run():
        out = []
        async for chunk in provider.stream(msgs, images=[frame]):
            out.append(chunk)
        return "".join(out)

    text = asyncio.run(run())
    assert text == 'open "Safari"\n'
    # Verify model + thought_level config options were requested
    cfg_calls = [m["params"] for m in transport.sent if m.get("method") == "session/set_config_option"]
    assert {"sessionId": "s-1", "configId": "model", "value": "gemini-4-hydrogen"} in cfg_calls
    assert {"sessionId": "s-1", "configId": "thought_level", "value": "low"} in cfg_calls
    # Verify image block was sent in session/prompt
    prompt_call = next(m["params"] for m in transport.sent if m.get("method") == "session/prompt")
    assert any(b.get("type") == "image" and b.get("mimeType") == "image/jpeg" for b in prompt_call["prompt"])
    # Verify tool permission was denied/cancelled
    assert seen_permission_reply.get("result", {}).get("outcome", {}).get("outcome") == "cancelled"


def test_antigravity_acp_reports_clear_sign_in_hint_on_auth_error():
    def handler(msg: dict) -> list[dict]:
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            return [{"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}}]
        if method == "session/new":
            return [
                {"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "Authentication required"}}
            ]
        return []

    transport = _FakeACPTransport(handler)
    provider = AntigravityProvider(
        "gemini-4-hydrogen",
        agy_bin="/usr/local/bin/agy",
        transport_factory=lambda argv, cwd: transport,
    )

    async def run():
        async for _ in provider.stream([Message("user", "hi")]):
            pass

    with pytest.raises(ProviderError, match="agy"):
        asyncio.run(run())


def test_antigravity_acp_reuses_persistent_session_across_turns():
    session_counter = 0

    def handler(msg: dict) -> list[dict]:
        nonlocal session_counter
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            return [{"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}}]
        if method == "session/new":
            session_counter += 1
            return [{"jsonrpc": "2.0", "id": mid, "result": {"sessionId": f"s-{session_counter}"}}]
        if method == "session/set_config_option":
            return [{"jsonrpc": "2.0", "id": mid, "result": {}}]
        if method == "session/prompt":
            sid = msg["params"]["sessionId"]
            return [
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": sid,
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": "click 100 200\n"},
                        },
                    },
                },
                {"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}},
            ]
        if method == "session/close":
            return [{"jsonrpc": "2.0", "id": mid, "result": {}}]
        return []

    transport = _FakeACPTransport(handler)
    provider = AntigravityProvider(
        "claude-sonnet-5-5",
        agy_bin="/usr/local/bin/agy",
        thought_level="low",
        transport_factory=lambda argv, cwd: transport,
    )
    f1 = Frame(jpeg=b"\xff\xd8\xff\xd9", width=640, height=400, t=0.0, seq=1)
    f2 = Frame(jpeg=b"\xff\xd8\xff\xd9", width=640, height=400, t=1.0, seq=2)

    async def run():
        await provider.warm()
        # Turn 1 uses the pre-warmed s-1 session
        t1 = "".join([c async for c in provider.stream([Message("system", "SYS"), Message("user", "Goal 1")], images=[f1])])
        # Turn 2 of the same task reuses s-1 without calling session/new again
        t2 = "".join([
            c async for c in provider.stream(
                [Message("system", "SYS"), Message("user", "Goal 1"), Message("assistant", "click 100 200"), Message("user", "Step 2 obs")],
                images=[f1, f2],
            )
        ])
        return t1, t2

    t1, t2 = asyncio.run(run())
    assert t1 == "click 100 200\n"
    assert t2 == "click 100 200\n"
    new_calls = [m for m in transport.sent if m.get("method") == "session/new"]
    assert len(new_calls) == 1
    prompts = [m["params"] for m in transport.sent if m.get("method") == "session/prompt"]
    assert len(prompts) == 2
    assert prompts[0]["sessionId"] == "s-1"
    assert prompts[1]["sessionId"] == "s-1"
    # Turn 2 sends only the latest screenshot (1 image, not 2) and delta text (without SYS)
    t2_images = [b for b in prompts[1]["prompt"] if b["type"] == "image"]
    t2_text = next(b["text"] for b in prompts[1]["prompt"] if b["type"] == "text")
    assert len(t2_images) == 1
    assert "SYS" not in t2_text
    assert "Step 2 obs" in t2_text


def test_acp_process_does_not_inherit_provider_secrets(monkeypatch):
    from freefall.providers.antigravity import _SubprocessACPTransport

    received = {}

    async def spawn(*argv, **kwargs):
        received.update(kwargs["env"])

    monkeypatch.setattr(asyncio, "create_subprocess_exec", spawn)
    monkeypatch.setenv("XDG_CONFIG_HOME", "/example/config")
    for key in ("GEMINI_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GITHUB_TOKEN", "CODEX_HOME"):
        monkeypatch.setenv(key, "private-test-value")
    asyncio.run(_SubprocessACPTransport(["/usr/bin/agy", "acp"]).start())
    assert received["XDG_CONFIG_HOME"] == "/example/config"
    assert "private-test-value" not in received.values()
