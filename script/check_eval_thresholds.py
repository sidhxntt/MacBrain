#!/usr/bin/env python3
"""Compares the latest eval results with eval/thresholds.json.

Prints file names, metric names and numbers only. Exits 1 when a threshold is
missed, a metric is missing, or there is no result to check.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


def select(value, path):
    """`a.b[key=value].c` inside parsed JSON, or None."""
    for part in path.split("."):
        name, selector = re.fullmatch(r"([^\[\]]+)(?:\[([^\[\]]+)\])?", part).groups()
        if not isinstance(value, dict) or name not in value:
            return None
        value = value[name]
        if selector:
            key, wanted = selector.split("=", 1)
            rows = value if isinstance(value, list) else []
            value = next((row for row in rows if isinstance(row, dict) and str(row.get(key)) == wanted), None)
            if value is None:
                return None
    return value


def latest(suite, directory):
    """The newest result of the suite (names start with a timestamp), and how
    many newer ones were passed over because they asked too few questions."""
    too_small = 0
    for path in sorted(directory.glob(suite.get("files", "*.json")), key=lambda p: p.name, reverse=True):
        try:
            report = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        row = select(report, suite["row"])
        if not isinstance(row, dict):
            continue
        if (row.get("n") or 0) < suite.get("minimumQuestions", 0):
            too_small += 1
            continue
        return path, report, row, too_small
    return None, None, None, too_small


def check(row, rule):
    """What is wrong (None when the rule holds), and the value as text."""
    value = row.get(rule["metric"])
    if isinstance(value, dict) and "hits" in value and "total" in value:
        hits, total = value["hits"], value["total"]
        text = f"{hits}/{total}"
        if "minimumHits" in rule and hits < rule["minimumHits"]:
            return f"below {rule['minimumHits']}", text
        if "minimumRatio" in rule and (total == 0 or hits / total < rule["minimumRatio"]):
            return f"below {rule['minimumRatio']:.0%}", text
        value = hits
    elif isinstance(value, (int, float)) and not isinstance(value, bool):
        text = f"{value:g}"
        if "minimum" in rule and value < rule["minimum"]:
            return f"below {rule['minimum']:g}", text
    else:
        return "not in the results", "missing"
    if "maximum" in rule and value > rule["maximum"]:
        return f"above {rule['maximum']:g}", text
    return None, text


def measured_on_this_code(revision, repository):
    """Whether Sources/ is the same now as at `revision`."""
    if not re.fullmatch(r"[0-9a-f]{7,40}", str(revision)):
        return False
    return subprocess.run(
        ["git", "-C", str(repository), "diff", "--quiet", revision, "--", "Sources"],
        capture_output=True,
    ).returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("thresholds", type=Path)
    parser.add_argument("results", type=Path)
    parser.add_argument("--repository", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--strict", action="store_true", help="fail when the results were measured on other code")
    arguments = parser.parse_args()

    failures = 0
    for suite in json.loads(arguments.thresholds.read_text())["suites"]:
        command = suite.get("command", "the eval")
        path, report, row, too_small = latest(suite, arguments.results)
        if too_small:
            print(f"    note  {suite['name']}: passed over {too_small} newer result(s) with fewer than {suite['minimumQuestions']} questions")
        if path is None:
            print(f"    FAIL  {suite['name']}: no result to check; run {command}")
            failures += 1
            continue
        print(f"    {suite['name']}: {path.name}")
        for rule in suite["checks"]:
            problem, text = check(row, rule)
            print(f"    {'FAIL' if problem else 'ok':4}  {rule['metric']} {text}" + (f" ({problem})" if problem else ""))
            failures += problem is not None
        if not measured_on_this_code(report.get("revision"), arguments.repository):
            print(f"    {'FAIL' if arguments.strict else 'WARN'}  measured on other code than this; run {command} again")
            failures += arguments.strict
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
