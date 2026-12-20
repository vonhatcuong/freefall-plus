"""Google Antigravity plan provider via the user's own official `agy acp` CLI.

Policy & security boundaries:
- Never downloads, installs, or patches `agy`.
- Never reads, extracts, stores, or proxies any Antigravity OAuth tokens or
  credential files; relies solely on the user's own signed-in local `agy` CLI.
- Launches `agy acp --sandbox` over stdio JSON-RPC (Agent Client Protocol) and
  cancels any `session/request_permission` request so the CLI acts strictly as
  a visual planner emitting Freefall command lines, never touching local files
  or running shell commands.
"""

from __future__ import annotations

import asyncio
import json
import os
import sys
from pathlib import Path
from typing import Any, AsyncIterator, Callable, Sequence

from .. import __version__
from ..redact import redact_provider_text
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

INSTALL_HINT = "Install Antigravity CLI (`agy`) and sign in with `agy` (or `agy acp --login`) in Terminal."
SIGN_IN_HINT = "Antigravity CLI is not signed in. Run `agy` (or `agy acp --login`) in Terminal to sign in with your Google account."

PLANNER_PREAMBLE = (
    "CRITICAL: You are running inside Freefall as a visual computer-use planner. "
    "Do NOT call any tools, do NOT run shell commands, do NOT read/edit files. "
    "Respond ONLY with raw Freefall command lines (one command per line, no prose, no markdown fences).\n\n"
)

_THOUGHT_MAP = {
    "off": "low",
    "minimal": "low",
    "low": "low",
    "medium": "medium",
    "high": "high",
    "extra": "xhigh",
    "xhigh": "xhigh",
}


def map_thought_level(level: str | None) -> str | None:
    lvl = (level or "").strip().lower()
    if not lvl or lvl == "auto":
        return None
    return _THOUGHT_MAP.get(lvl)


def _trusted_executable(path: Path) -> bool:
    try:
        st = path.stat()
    except OSError:
        return False
    if not path.is_file() or not os.access(path, os.X_OK):
        return False
    if sys.platform != "win32" and (st.st_mode & 0o022):
        return False  # group- or world-writable
    return True


def find_agy(config: Any = None) -> str | None:
    """Locate the user's installed `agy` binary in trusted folders or absolute PATH."""
    configured = str(getattr(config, "agy_bin", "") or "").strip() if config is not None else ""
    if configured:
        p = Path(configured).expanduser()
        return str(p) if p.is_absolute() and _trusted_executable(p) else None

    home = Path.home()
    candidates = [
        home / ".local" / "bin" / "agy",
        Path("/opt/homebrew/bin/agy"),
        Path("/usr/local/bin/agy"),
    ]
    for folder in os.environ.get("PATH", "").split(os.pathsep):
        if folder and os.path.isabs(folder):
            candidates.append(Path(folder) / "agy")
    for c in candidates:
        if _trusted_executable(c):
            return str(c)
    return None


class _ACPTransport:
    async def write_line(self, line: str) -> None:
        raise NotImplementedError

    async def read_line(self) -> str | None:
        raise NotImplementedError

    async def close(self) -> None:
        raise NotImplementedError


class _SubprocessACPTransport(_ACPTransport):
    def __init__(self, argv: list[str], cwd: str | None = None):
        self._argv = argv
        self._cwd = cwd
        self._proc: asyncio.subprocess.Process | None = None

    async def start(self) -> None:
        # Keep the CLI's own login and network settings available without
        # passing the brain's provider credentials to another process.
        from .chatgpt import child_env

        env = child_env(self._argv[0])
        env.pop("CODEX_HOME", None)
        for key in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA",
                    "USERPROFILE", "SYSTEMROOT", "TEMP", "TMP"):
            if key in os.environ:
                env[key] = os.environ[key]
        self._proc = await asyncio.create_subprocess_exec(
            *self._argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            cwd=self._cwd,
            env=env,
            limit=16 * 1024 * 1024,
        )

    async def write_line(self, line: str) -> None:
        if self._proc is None or self._proc.stdin is None:
            raise ProviderError("Antigravity ACP process is not running")
        self._proc.stdin.write((line + "\n").encode("utf-8"))
        await self._proc.stdin.drain()

    async def read_line(self) -> str | None:
        if self._proc is None or self._proc.stdout is None:
            return None
        raw = await self._proc.stdout.readline()
        if not raw:
            return None
        return raw.decode("utf-8", errors="replace").strip()

    async def close(self) -> None:
        proc, self._proc = self._proc, None
        if proc is None:
            return
        if proc.stdin is not None:
            try:
                proc.stdin.close()
            except Exception:
                pass
        try:
            proc.terminate()
            await asyncio.wait_for(proc.wait(), timeout=2.0)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass


class _ACPClient:
    """Minimal JSON-RPC 2.0 stdio client for `agy acp --sandbox`."""

    def __init__(self, transport: _ACPTransport):
        self._transport = transport
        self._next_id = 0
        self._pending: dict[int, asyncio.Future[dict[str, Any]]] = {}
        self._session_queues: dict[str, asyncio.Queue[dict[str, Any]]] = {}
        self._reader: asyncio.Task[None] | None = None
        self.initialized = False
        self.closed = False

    async def start(self) -> None:
        if isinstance(self._transport, _SubprocessACPTransport):
            await self._transport.start()
        self._reader = asyncio.create_task(self._read_loop())
        await self.request(
            "initialize",
            {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "freefall", "version": __version__},
            },
            timeout=15.0,
        )
        self.initialized = True

    async def _read_loop(self) -> None:
        try:
            while not self.closed:
                line = await self._transport.read_line()
                if line is None:
                    break
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if not isinstance(msg, dict):
                    continue
                method = msg.get("method")
                mid = msg.get("id")
                # Server-to-client request: deny any tool permission immediately.
                if method == "session/request_permission" and mid is not None:
                    await self._send(
                        {
                            "jsonrpc": "2.0",
                            "id": mid,
                            "result": {"outcome": {"outcome": "cancelled"}},
                        }
                    )
                    continue
                if method is not None and mid is not None:
                    await self._send(
                        {
                            "jsonrpc": "2.0",
                            "id": mid,
                            "error": {"code": -32601, "message": "not supported by Freefall"},
                        }
                    )
                    continue
                if method == "session/update":
                    params = msg.get("params") or {}
                    sid = str(params.get("sessionId") or "")
                    q = self._session_queues.get(sid)
                    if q is not None:
                        q.put_nowait(params)
                    continue
                if mid is not None and mid in self._pending:
                    fut = self._pending.pop(mid)
                    if not fut.done():
                        fut.set_result(msg)
        finally:
            self.closed = True
            for fut in list(self._pending.values()):
                if not fut.done():
                    fut.set_exception(ProviderError("Antigravity ACP process exited unexpectedly"))
            self._pending.clear()
            for q in list(self._session_queues.values()):
                q.put_nowait({"_eof": True})

    async def _send(self, payload: dict[str, Any]) -> None:
        await self._transport.write_line(json.dumps(payload))

    async def request(self, method: str, params: dict[str, Any], *, timeout: float = 30.0) -> dict[str, Any]:
        if self.closed:
            raise ProviderError("Antigravity ACP client is closed")
        self._next_id += 1
        req_id = self._next_id
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[dict[str, Any]] = loop.create_future()
        self._pending[req_id] = fut
        await self._send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
        try:
            msg = await asyncio.wait_for(fut, timeout=timeout)
        except TimeoutError as exc:
            self._pending.pop(req_id, None)
            raise ProviderError(f"Antigravity ACP {method} timed out") from exc
        if "error" in msg and msg["error"] is not None:
            err = msg["error"] if isinstance(msg["error"], dict) else {}
            code = err.get("code")
            detail = redact_provider_text(str(err.get("message") or "unknown error"))[:220]
            if code == -32000 or "authentication required" in detail.lower() or "sign in" in detail.lower():
                raise ProviderError(SIGN_IN_HINT)
            raise ProviderError(f"Antigravity ACP error ({code}): {detail}")
        return msg.get("result") or {}

    def subscribe(self, session_id: str) -> asyncio.Queue[dict[str, Any]]:
        q: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
        self._session_queues[session_id] = q
        return q

    def unsubscribe(self, session_id: str) -> None:
        self._session_queues.pop(session_id, None)

    async def close(self) -> None:
        self.closed = True
        if self._reader is not None:
            self._reader.cancel()
        await self._transport.close()


_SHARED_CLIENTS: dict[tuple[str, str], _ACPClient] = {}


class _WarmSession:
    def __init__(self, client: _ACPClient, session_id: str):
        self.client = client
        self.session_id = session_id
        self.system_sig: str = ""
        self.first_user: str = ""
        self.convo_len: int = 0
        self.turns: int = 0


_SHARED_SESSIONS: dict[tuple[int, str, str], _WarmSession] = {}


def _build_prompt_blocks(messages: list[Message], images: Sequence[Frame]) -> list[dict[str, Any]]:
    system = "\n\n".join(m.content for m in messages if m.role == "system" and m.content)
    convo = [m for m in messages if m.role != "system"]
    if len(convo) == 1 and convo[0].role == "user":
        body = convo[0].content
    else:
        body = "\n\n".join(f"[{m.role}]\n{m.content}" for m in convo)
    text = (
        PLANNER_PREAMBLE
        + (f"{system}\n\n" if system else "")
        + (body or "Inspect the screen and choose the next commands.")
        + "\n\nRemember: output ONLY raw Freefall command lines (no prose, no markdown fences)."
    )
    blocks: list[dict[str, Any]] = [
        {"type": "image", "mimeType": f.mime, "data": f.b64()} for f in images
    ]
    blocks.append({"type": "text", "text": text})
    return blocks


def _build_delta_blocks(latest_user: str, images: Sequence[Frame]) -> list[dict[str, Any]]:
    frames = list(images)[-1:] if images else []
    blocks: list[dict[str, Any]] = [
        {"type": "image", "mimeType": f.mime, "data": f.b64()} for f in frames
    ]
    text = (
        (latest_user or "Inspect the updated screen and choose the next commands.")
        + "\n\nRemember: output ONLY raw Freefall command lines (no prose, no markdown fences)."
    )
    blocks.append({"type": "text", "text": text})
    return blocks


class AntigravityProvider:
    """Plans using the user's own signed-in Antigravity CLI (`agy acp --sandbox`)."""

    supports_images = True
    supports_audio_in = False
    coordinate_space = "norm1000"

    def __init__(
        self,
        model: str = "",
        *,
        agy_bin: str | None = None,
        workdir: str | None = None,
        thought_level: str | None = None,
        transport_factory: Callable[[list[str], str | None], _ACPTransport] | None = None,
        turn_timeout_s: float = 90.0,
    ):
        clean = (model or "").strip()
        self.model = "" if clean.lower() in ("", "default", "auto") else clean
        self.name = f"antigravity:{self.model or 'default'}"
        # Gemini models write 0-1000 grid coordinates; Claude models write frame pixels.
        self.coordinate_space = "pixels" if self.model.lower().startswith("claude") else "norm1000"
        self.agy_bin = agy_bin
        self.workdir = workdir
        self.thought_level = thought_level
        self._factory = transport_factory
        self.turn_timeout_s = turn_timeout_s
        self.timing = StreamTiming()
        self._local_client: _ACPClient | None = None
        self._local_session: _WarmSession | None = None

    async def _client(self) -> _ACPClient:
        if not self.agy_bin:
            raise ProviderError(INSTALL_HINT)
        wd = self.workdir or str(Path.home() / ".freefall" / "antigravity-workdir")
        if self._factory is None:
            Path(wd).mkdir(mode=0o700, parents=True, exist_ok=True)
            key = (self.agy_bin, wd)
            existing = _SHARED_CLIENTS.get(key)
            if existing is not None and not existing.closed:
                return existing
            transport = _SubprocessACPTransport([self.agy_bin, "acp", "--sandbox", "--disable-telemetry"], cwd=wd)
            client = _ACPClient(transport)
            await client.start()
            _SHARED_CLIENTS[key] = client
            return client
        if self._local_client is not None and not self._local_client.closed:
            return self._local_client
        transport = self._factory([self.agy_bin, "acp", "--sandbox"], wd)
        client = _ACPClient(transport)
        await client.start()
        self._local_client = client
        return client

    def _get_cached_session(self, client: _ACPClient) -> _WarmSession | None:
        if self._factory is not None:
            s = self._local_session
            return s if (s is not None and s.client is client and not client.closed) else None
        key = (id(client), self.model, self.thought_level or "")
        s = _SHARED_SESSIONS.get(key)
        return s if (s is not None and s.client is client and not client.closed) else None

    def _set_cached_session(self, client: _ACPClient, session: _WarmSession | None) -> None:
        if self._factory is not None:
            self._local_session = session
            return
        key = (id(client), self.model, self.thought_level or "")
        if session is None:
            _SHARED_SESSIONS.pop(key, None)
        else:
            _SHARED_SESSIONS[key] = session

    async def _new_session(self, client: _ACPClient) -> _WarmSession:
        wd = self.workdir or str(Path.home() / ".freefall" / "antigravity-workdir")
        created = await client.request("session/new", {"cwd": wd, "mcpServers": []}, timeout=20.0)
        session_id = str(created.get("sessionId") or "")
        if not session_id:
            raise ProviderError("Antigravity ACP session/new returned no sessionId")
        cfg_calls = []
        if self.model:
            cfg_calls.append(
                client.request(
                    "session/set_config_option",
                    {"sessionId": session_id, "configId": "model", "value": self.model},
                    timeout=10.0,
                )
            )
        if self.thought_level:
            cfg_calls.append(
                client.request(
                    "session/set_config_option",
                    {"sessionId": session_id, "configId": "thought_level", "value": self.thought_level},
                    timeout=10.0,
                )
            )
        if cfg_calls:
            await asyncio.gather(*cfg_calls, return_exceptions=True)
        return _WarmSession(client, session_id)

    async def _close_session_quietly(self, session: _WarmSession | None) -> None:
        if session is None or session.client.closed:
            return
        try:
            await session.client.request("session/close", {"sessionId": session.session_id}, timeout=2.0)
        except Exception:
            pass

    async def warm(self) -> None:
        client = await self._client()
        if self._get_cached_session(client) is None:
            self._set_cached_session(client, await self._new_session(client))

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        self.timing = StreamTiming()
        client = await self._client()
        system_sig = "\n\n".join(m.content for m in messages if m.role == "system" and m.content)
        convo = [m for m in messages if m.role != "system"]
        first_user = convo[0].content if convo else ""

        cached = self._get_cached_session(client)
        is_delta = False
        if cached is not None and cached.turns == 0:
            # Pre-warmed unused session: 0 ms startup!
            active = cached
        elif (
            cached is not None
            and cached.turns < 12
            and cached.system_sig == system_sig
            and cached.first_user == first_user
            and len(convo) == cached.convo_len + 2
            and convo[-2].role == "assistant"
            and convo[-1].role == "user"
        ):
            # Continuation turn of the same task: reuse warm KV-cache session!
            active = cached
            is_delta = True
        else:
            if cached is not None:
                self._set_cached_session(client, None)
                asyncio.create_task(self._close_session_quietly(cached))
            active = await self._new_session(client)
            self._set_cached_session(client, active)

        session_id = active.session_id
        queue = client.subscribe(session_id)
        blocks = (
            _build_delta_blocks(convo[-1].content, images)
            if is_delta
            else _build_prompt_blocks(messages, images)
        )
        prompt_task = asyncio.create_task(
            client.request(
                "session/prompt",
                {"sessionId": session_id, "prompt": blocks},
                timeout=self.turn_timeout_s,
            )
        )
        self.timing.mark_headers()
        completed_cleanly = False
        try:
            while True:
                if prompt_task.done():
                    while not queue.empty():
                        ev = queue.get_nowait()
                        chunk = _extract_text_chunk(ev)
                        if chunk:
                            self.timing.mark_token()
                            yield chunk
                    await prompt_task  # surface any error
                    completed_cleanly = True
                    break
                get_task = asyncio.create_task(queue.get())
                done, pending = await asyncio.wait(
                    {prompt_task, get_task},
                    timeout=self.turn_timeout_s,
                    return_when=asyncio.FIRST_COMPLETED,
                )
                for p in pending:
                    if p is get_task:
                        p.cancel()
                if not done:
                    prompt_task.cancel()
                    raise ProviderError(f"Antigravity ACP turn timed out after {self.turn_timeout_s:.0f} s")
                if get_task in done and not get_task.cancelled():
                    ev = get_task.result()
                    if ev.get("_eof"):
                        if prompt_task.done():
                            await prompt_task
                            completed_cleanly = True
                            break
                        raise ProviderError("Antigravity ACP stream closed mid-turn")
                    chunk = _extract_text_chunk(ev)
                    if chunk:
                        self.timing.mark_token()
                        yield chunk
        finally:
            client.unsubscribe(session_id)
            if completed_cleanly:
                active.system_sig = system_sig
                active.first_user = first_user
                active.convo_len = len(convo)
                active.turns += 1
            else:
                if not prompt_task.done():
                    prompt_task.cancel()
                self._set_cached_session(client, None)
                await self._close_session_quietly(active)
            self.timing.mark_done()


def _extract_text_chunk(params: dict[str, Any]) -> str:
    update = params.get("update")
    if not isinstance(update, dict):
        return ""
    if update.get("sessionUpdate") != "agent_message_chunk":
        return ""
    content = update.get("content")
    if isinstance(content, dict) and content.get("type") == "text":
        return str(content.get("text") or "")
    return ""


def create(model: str, config: Any) -> AntigravityProvider:
    data_dir = Path(getattr(config, "data_dir", "") or Path.home() / ".freefall").expanduser()
    return AntigravityProvider(
        model,
        agy_bin=find_agy(config),
        workdir=str(data_dir / "antigravity-workdir"),
        thought_level=map_thought_level(getattr(config, "thinking_level", "")),
    )
