#!/usr/bin/env python3
"""Require matching literal-path observations on both filesystem classes."""

import argparse
import json
from pathlib import Path


def compare(paths):
    reports = [json.loads(path.read_text(encoding="utf-8")) for path in paths]
    if len(reports) < 2 or {report["case_sensitive"] for report in reports} != {False, True}:
        raise ValueError("Need actual case-sensitive and case-insensitive filesystem observations")
    if len({report["version"] for report in reports}) != 1:
        raise ValueError("Case comparison requires the same release version")
    portable = []
    for report in reports:
        common = dict(report["checks"])
        siblings = common.pop("case-distinct-siblings", None)
        if report["case_sensitive"] != (siblings is not None):
            raise ValueError("Case-distinct sibling verification is missing or inapplicable")
        portable.append(common)
    for report, common in zip(reports[1:], portable[1:], strict=True):
        if common.keys() != portable[0].keys():
            raise ValueError(f"Different portable test coverage: {report['host']}")
        for name, expected in portable[0].items():
            if common[name] != expected:
                raise ValueError(f"Literal-path case {name!r} differs: {report['host']}")
    return {"version": reports[0]["version"], "portable_checks": len(portable[0]),
            "matched": portable[0], "observations": [
                {key: report[key] for key in ("host", "case_sensitive", "archive_sha256")}
                for report in reports]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="+")
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    result = compare(args.reports)
    args.report.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"{result['portable_checks']} literal-path observations match across {len(args.reports)} environments")


if __name__ == "__main__":
    main()
