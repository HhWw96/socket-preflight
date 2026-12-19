#!/usr/bin/env python3
"""Compare two snapshot ZIPs, then independently gate exactly the proposed bytes."""

import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import zipfile
import zlib

from deployment_pipeline import release
from gate_bundle import extract_bundle, read_bounded, run_gate, save_receipt, sha, validate_plan_roots


def materialize(data, root):
    root.mkdir()
    paths = extract_bundle(data, root)
    plan = root / "plan.json"
    validate_plan_roots(plan.read_bytes(), paths)
    return plan


def compare_inputs(work, original, proposed, executable, unit, strategy, allowed):
    old = materialize(original, work / "old")
    new = materialize(proposed, work / "new")
    tool = work / "tool.cjs"
    tool.write_bytes(executable)
    command = ["node", tool, "repair", "--original", old, "--proposed", new,
               "--unit", unit]
    if strategy:
        command.append("--strategy")
        if allowed:
            command.extend(["--allow-interruption", allowed])
    command.append("--json")
    proc = subprocess.run(command, cwd=work, capture_output=True, timeout=60)
    report = json.loads(proc.stdout)
    if (not isinstance(report, dict) or proc.returncode not in (0, 1, 2, 3)
            or report.get("exit_code") != proc.returncode):
        raise ValueError("Repair process and JSON disagree")
    if strategy and proc.returncode == 0:
        raise ValueError("Strategy analysis must never authorize a handoff")
    if proc.returncode == 0 and not (
            report.get("status") == "verified" and report.get("complete") is True
            and report.get("mode") == "strict" and report.get("original_exit") == 1
            and report.get("proposed_exit") == 0 and report.get("differences") == []):
        raise ValueError("Incomplete strict comparison")
    return tool, report


def rehearse(args):
    original, proposed, executable = [read_bounded(p) for p in
                                      (args.original, args.proposed, args.cli)]
    args.out.mkdir(parents=True, exist_ok=False)
    out = args.out.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="repair-gate-") as tmp:
        work = Path(tmp).resolve(strict=True)
        tool, report = compare_inputs(work, original, proposed, executable, args.unit,
                                      args.strategy, args.allow_interruption)
        comparison = {"kind": "repair-comparison", "unit": args.unit,
                      "original_sha256": sha(original), "proposed_sha256": sha(proposed),
                      "tool_sha256": sha(executable), "analysis": report}
        ready = (args.strategy and report.get("mode") == "strategy"
                 and report.get("status") == "review_required" and report["exit_code"] == 2
                 and report.get("complete") is True and report.get("differences") == []
                 and report.get("affected") and set(report["affected"]) <= set(report["permitted"]))
        if ready:
            # Hash only deterministic analysis and actual input bytes. A new
            # invocation re-evaluates both plans rather than trusting a report.
            canonical = json.dumps(comparison, sort_keys=True, separators=(",", ":")).encode()
            comparison["review_id"] = sha(canonical)
        save_receipt(out / "comparison.json", comparison)
        if args.accept is not None:
            if not ready or args.accept != comparison["review_id"]:
                raise ValueError("Review does not match the current strategy and inputs")
            save_receipt(out / "selection.json", {"kind": "strategy-selection",
                         "review_id": args.accept, "proposed_sha256": sha(proposed),
                         "affected": report["affected"]})
        elif report["exit_code"]:
            if ready:
                print("Review required. Inspect comparison.json before selecting this proposal.")
            return report["exit_code"]
        frozen = work / "proposed.zip"
        frozen.write_bytes(proposed)
        receipt = run_gate(frozen, tool)
        save_receipt(out / "receipt.json", receipt)
        if receipt["exit_code"]:
            return receipt["exit_code"]
        if (receipt["bundle_sha256"] != comparison["proposed_sha256"]
                or receipt["cli_sha256"] != comparison["tool_sha256"]
                or read_bounded(args.original) != original):
            raise ValueError("Unexpected change between comparison and gate")
        release(args.proposed, args.cli, out / "receipt.json", out / "would-deploy.json")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("original", "proposed", "cli", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    parser.add_argument("--unit", required=True)
    parser.add_argument("--strategy", action="store_true")
    parser.add_argument("--allow-interruption")
    parser.add_argument("--accept", help="Explicitly chosen review_id from a previous comparison")
    args = parser.parse_args()
    if not args.strategy and (args.accept is not None or args.allow_interruption is not None):
        print("Strategy options require --strategy")
        return 3
    try:
        return rehearse(args)
    except (ValueError, OSError, RuntimeError, KeyError, EOFError, zipfile.BadZipFile,
            zlib.error, subprocess.SubprocessError) as error:
        print(f"Repair verification stopped: {error}")
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
