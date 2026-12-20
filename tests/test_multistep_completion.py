"""Regression tests ensuring Live delegates multi-step goals and Planner does not stop after 1 action."""

from __future__ import annotations

from freefall.brain.prompt import system_prompt
from freefall.live.agent import LIVE_PROMPT, TOOLS


def test_live_prompt_routes_multistep_goals_to_delegate_instead_of_single_act():
    assert 'task(op="delegate"' in LIVE_PROMPT
    low = LIVE_PROMPT.lower()
    assert "multi-step" in low
    assert "do not" in low and "single" in low or "1-step" in low
    task_tool = next(t for t in TOOLS if t.name == "task")
    assert "multi-step" in task_tool.description.lower()


def test_planner_prompt_forbids_premature_done_after_first_action():
    prompt = system_prompt(app_client=True, platform="macos")
    low = prompt.lower()
    assert "never write done in the same turn as open" in low
    assert "every part" in low
