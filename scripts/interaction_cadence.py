"""Summarize local interaction timing without exporting individual events.

Pass one or more history database paths explicitly. Only event categories and
creation times are selected. No commands, text, images, identifiers or absolute
timestamps are included in the report. No network access or action execution.
"""

import argparse
import json
import math
import sqlite3
import statistics
from contextlib import closing
from pathlib import Path


def summarize(path: Path) -> dict:
    times = {"command": [], "command_result": []}
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("PRAGMA query_only = ON")
        for kind, created in db.execute(
            "SELECT kind, created FROM history_items WHERE kind IN ('command', 'command_result') ORDER BY created"
        ):
            if not isinstance(created, (int, float)) or not math.isfinite(created):
                raise ValueError("Invalid event timestamp")
            times[kind].append(created)

    report = {}
    for kind, stamps in times.items():
        gaps = [(b - a) * 1000 for a, b in zip(stamps, stamps[1:])]
        report[kind] = {
            "count": len(stamps),
            "median_gap_ms": round(statistics.median(gaps), 1) if gaps else None,
            "gaps_over_5s": sum(gap > 5000 for gap in gaps),
        }
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("databases", type=Path, nargs="+")
    paths = parser.parse_args().databases
    print(json.dumps([summarize(path) for path in paths], indent=2))
