"""Tests for configurable model pipeline (decider, live, grounder) and thinking levels."""

from __future__ import annotations

import pytest

from freefall.cli import _config_from_args, build_parser
from freefall.config import CWD_CONFIG_UNTRUSTED, Config, ConfigError, load_config
from freefall.live import make_backend
from freefall.providers.gemini import create as create_gemini
from freefall.providers.gemini import resolve_thinking
from freefall.providers.gemini_computer_use import create as create_gemini_cu
from freefall.providers.openai_compatible import create as create_openai_compat


def test_cwd_config_untrusted_blocks_thinking_levels():
    assert "thinking_level" in CWD_CONFIG_UNTRUSTED
    assert "live_thinking_level" in CWD_CONFIG_UNTRUSTED


def test_serve_cli_flags_override_pipeline_and_thinking(tmp_path):
    cfg_file = tmp_path / "config.toml"
    cfg_file.write_text('decider = "local"\nlive_provider = "gemini-live:gemini-live-1"\n')

    args = build_parser().parse_args(
        [
            "serve",
            "--config",
            str(cfg_file),
            "--decider",
            "gemini-decision:gemini-decision-2",
            "--live-provider",
            "gemini-live:gemini-4-live",
            "--live-thinking",
            "low",
            "--grounder",
            "gemini-computer-use:gemini-3.5-flash-lite",
            "--thinking-level",
            "medium",
        ]
    )
    cfg = _config_from_args(args)
    assert cfg.decider == "gemini-decision:gemini-decision-2"
    assert cfg.live_provider == "gemini-live:gemini-4-live"
    assert cfg.live_thinking_level == "low"
    assert cfg.grounder == "gemini-computer-use:gemini-3.5-flash-lite"
    assert cfg.thinking_level == "medium"


def test_serve_cli_allows_empty_grounder_for_ax_only(tmp_path):
    cfg_file = tmp_path / "config.toml"
    cfg_file.write_text('grounder = "gemini-computer-use:gemini-3.5-flash-lite"\n')
    args = build_parser().parse_args(["serve", "--config", str(cfg_file), "--grounder", ""])
    cfg = _config_from_args(args)
    assert cfg.grounder == ""


def test_config_rejects_invalid_thinking_levels(tmp_path):
    cfg_file = tmp_path / "bad.toml"
    cfg_file.write_text('thinking_level = "ultra"\n')
    with pytest.raises(ConfigError):
        load_config(cfg_file)

    cfg_file2 = tmp_path / "bad_live.toml"
    cfg_file2.write_text('live_thinking_level = "off"\n')
    with pytest.raises(ConfigError):
        load_config(cfg_file2)


def test_auto_normalizes_to_empty_default(tmp_path):
    cfg_file = tmp_path / "auto.toml"
    cfg_file.write_text('thinking_level = "auto"\nlive_thinking_level = "auto"\n')
    cfg = load_config(cfg_file)
    assert cfg.thinking_level == ""
    assert cfg.live_thinking_level == ""


def test_gemini_resolve_thinking_levels():
    assert resolve_thinking("gemini-3.5-flash-lite", "") == {"thinkingLevel": "minimal"}
    assert resolve_thinking("gemini-3.5-flash-lite", "high") == {"thinkingLevel": "high"}
    assert resolve_thinking("gemini-3.5-flash-lite", "off") == {"thinkingLevel": "minimal"}
    assert resolve_thinking("gemini-4-neon", "minimal") == {"thinkingLevel": "low"}
    assert resolve_thinking("gemini-4-neon", "medium") == {"thinkingLevel": "medium"}
    assert resolve_thinking("gemini-2.5-flash", "off") == {"thinkingBudget": 0}
    assert resolve_thinking("gemini-2.5-flash", "medium") == {"thinkingBudget": 4096}
    assert resolve_thinking("gemini-decision-2", "high") is None


def test_gemini_and_computer_use_providers_respect_thinking_level(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test-key")
    cfg = Config(thinking_level="medium")
    p = create_gemini("gemini-3.5-flash-lite", cfg)
    assert p.thinking == {"thinkingLevel": "medium"}

    cu = create_gemini_cu("gemini-4-neon", cfg)
    assert cu.thinking_level == "medium"

    cfg_auto = Config(thinking_level="")
    cu_auto = create_gemini_cu("gemini-4-neon", cfg_auto)
    assert cu_auto.thinking_level == "low"


def test_openai_compatible_respects_thinking_level():
    cfg_med = Config(thinking_level="medium")
    p = create_openai_compat("qwen3-vl:8b", cfg_med, vendor="ollama")
    assert p.think_off is False
    assert p.reasoning_effort == "medium"

    cfg_off = Config(thinking_level="off")
    p_off = create_openai_compat("qwen3-vl:8b", cfg_off, vendor="ollama")
    assert p_off.think_off is True


def test_live_backend_reads_live_thinking_level(monkeypatch):
    monkeypatch.setenv("GEMINI_API_KEY", "test-key")
    # Default / minimal keeps thinking_level=None (fastest, compatible with 3.8 & 4 live)
    cfg_min = Config(live_thinking_level="minimal")
    b_min = make_backend("gemini-live:gemini-4-live", cfg_min, silence_ms=750)
    assert b_min.config.thinking_level is None

    # Low/Medium/High passed through for gemini-4-live
    cfg_med = Config(live_thinking_level="medium")
    b_med = make_backend("gemini-live:gemini-4-live", cfg_med, silence_ms=750)
    assert b_med.config.thinking_level == "medium"

    # gemini-3.8-live rejects thinkingLevel, so it stays None safely
    b_38 = make_backend("gemini-live:gemini-3.8-live", cfg_med, silence_ms=750)
    assert b_38.config.thinking_level is None

    # gemini-duplex (interactions) respects live_thinking_level
    b_dup = make_backend("gemini-duplex:gemini-live-duplex-1", cfg_med)
    assert b_dup.thinking == "medium"
