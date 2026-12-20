"""Regression tests for Drive-mode open non-activation feedback and web-service URL guidance."""

from __future__ import annotations

import asyncio

from brain_host import as_brain_host
from freefall.brain.prompt import system_prompt
from test_issue86_background_done import FakeDecider, make


def test_drive_open_without_done_warns_next_turn_when_app_did_not_come_forward():
    """When `open "Google Sheets"` hits a launcher shim that exits without
    bringing Google Sheets to the front, Turn 2 must immediately be told not to
    repeat `open "Google Sheets"` and to open an https:// URL or click the browser."""
    scripts = [
        'open "Google Sheets"\n',
        'open "https://docs.google.com/spreadsheets"\ndone "Opened Google Sheets in browser."\n',
    ]
    decider = FakeDecider({"risk": 0, "step_done": 0.95})
    brain, provider, _, _ = make(
        scripts,
        decider=decider,
        max_turns=3,
        app_response_timeout_s=0.05,
        early_done_threshold=None,
    )
    brain.cfg.dry_run = False
    brain.frontmost_app = lambda: "Google Chrome"

    result = asyncio.run(brain.run("open Google Sheets and paste links"))
    assert result.status == "done"
    assert result.turns == 2
    ctx2 = provider.calls[1]["messages"][1].content
    assert '"Google Sheets" is not in front (the frontmost app is "Google Chrome")' in ctx2
    assert "https://" in ctx2


def test_macos_app_client_prompt_guides_web_services_to_https_urls():
    prompt = system_prompt(app_client=True, platform="macos")
    assert 'open "https://' in prompt
    assert "Google Sheets" in prompt or "websites" in prompt.lower()


def test_drive_url_replans_dependent_input_before_early_done(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    brain, provider, _, _ = make(
        [
            'open "https://www.youtube.com"\nclick 1 2\ntype "wrong field"\npress return\ndone "played"\n',
            'click 210 350\ndone "playing"\n',
        ],
        app_client=True,
        platform="macos",
        dry_run=False,
        app_response_timeout_s=0.01,
        verify_done=False,
    )
    result = asyncio.run(brain.run("Open YouTube, search for nhạc Lofi and play the second video"))
    assert [t.command for t in result.timings][:2] == ['open "https://www.youtube.com"', "click 210 350"]
    assert "Actions after opening the URL were deferred" in provider.calls[1]["messages"][1].content
    assert all("wrong field" not in t.command for t in result.timings)


def test_drive_single_open_can_still_finish(monkeypatch):
    as_brain_host(monkeypatch, "macos")
    brain, _, _, _ = make(
        ['open "https://www.youtube.com"\ndone "opened"\n'],
        app_client=True,
        platform="macos",
        dry_run=False,
        app_response_timeout_s=0.01,
        verify_done=False,
    )
    result = asyncio.run(brain.run("Open YouTube"))
    assert result.status == "done" and result.turns == 1
