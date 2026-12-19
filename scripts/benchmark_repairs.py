#!/usr/bin/env python3
"""Measure fresh CLI processes for the two shipped comparisons."""

import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--runs", type=int, default=7)
    args = parser.parse_args()
    if args.runs < 3:
        parser.error("At least three measured rounds are required")
    cli = args.cli.resolve(strict=True)
    root = Path(__file__).resolve().parents[1] / "examples/rollout"
    output = {"cli_sha256": hashlib.sha256(cli.read_bytes()).hexdigest(),
              "node": subprocess.check_output(["node", "--version"], text=True).strip(),
              "warmups": 2, "runs": args.runs, "cases": {}}
    cases = [
        ("strict", "repair.json", [], 0, "verified"),
        ("strategy", "pause.json", ["--strategy", "--allow-interruption",
                                    "legacy.socket,next.socket"], 2, "review_required"),
    ]
    for index in range(-2, args.runs):
        for name, plan, flags, code, status in cases[::1 if index % 2 else -1]:
            command = ["node", cli, "repair", "--original", "bad.json", "--proposed",
                       plan, "--unit", "next.socket", *flags, "--json"]
            start = time.perf_counter_ns()
            proc = subprocess.run(command, cwd=root, capture_output=True, timeout=30)
            elapsed = (time.perf_counter_ns() - start) / 1_000_000
            report = json.loads(proc.stdout)
            digest = hashlib.sha256(proc.stdout).hexdigest()
            row = output["cases"].setdefault(name, {"ms": [], "status": status,
                "result_sha256": digest, "exit_code": code, "version": report["version"]})
            if (report["mode"] != name or report["status"] != status or not report["complete"]
                    or proc.returncode != code or report["exit_code"] != code
                    or row["result_sha256"] != digest):
                raise ValueError(f"Unexpected {name} result in round {index}")
            if index >= 0:
                row["ms"].append(round(elapsed, 3))
    for name, row in output["cases"].items():
        row["median_ms"] = statistics.median(row["ms"])
        print(name, row["median_ms"], "ms")
    args.report.write_text(json.dumps(output, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
