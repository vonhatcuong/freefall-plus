import importlib.util
import sqlite3
from contextlib import closing
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "interaction_cadence.py"


@pytest.mark.skipif(not SCRIPT.exists(), reason="requires local analysis script")
def test_cadence_only_uses_timing_and_keeps_idle_gaps(tmp_path):
    spec = importlib.util.spec_from_file_location("interaction_cadence", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    path = tmp_path / "test #1.sqlite3"
    with closing(sqlite3.connect(path)) as db:
        db.execute("CREATE TABLE history_items(kind TEXT, created REAL)")
        db.executemany(
            "INSERT INTO history_items VALUES (?, ?)",
            [("command", 9), ("command", 1), ("command", 2), ("command_result", 2.1), ("other", 3)],
        )
        db.commit()
    original = path.read_bytes()
    assert module.summarize(path) == {
        "command": {"count": 3, "median_gap_ms": 4000.0, "gaps_over_5s": 1},
        "command_result": {"count": 1, "median_gap_ms": None, "gaps_over_5s": 0},
    }
    assert path.read_bytes() == original
