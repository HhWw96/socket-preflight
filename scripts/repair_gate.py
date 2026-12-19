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


def compare_inputs(work, original, proposed, executable, unit):
    old = materialize(original, work / "old")
    new = materialize(proposed, work / "new")
    tool = work / "tool.cjs"
    tool.write_bytes(executable)
    command = ["node", tool, "repair", "--original", old, "--proposed", new,
               "--unit", unit, "--json"]
    proc = subprocess.run(command, cwd=work, capture_output=True, timeout=60)
    report = json.loads(proc.stdout)
    if (not isinstance(report, dict) or proc.returncode not in (0, 1, 2, 3)
            or report.get("exit_code") != proc.returncode):
        raise ValueError("Repair process and JSON disagree")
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
        tool, report = compare_inputs(work, original, proposed, executable, args.unit)
        comparison = {"kind": "repair-comparison", "unit": args.unit,
                      "original_sha256": sha(original), "proposed_sha256": sha(proposed),
                      "tool_sha256": sha(executable), "analysis": report}
        save_receipt(out / "comparison.json", comparison)
        if report["exit_code"]:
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
    args = parser.parse_args()
    try:
        return rehearse(args)
    except (ValueError, OSError, RuntimeError, KeyError, EOFError, zipfile.BadZipFile,
            zlib.error, subprocess.SubprocessError) as error:
        print(f"Repair verification stopped: {error}")
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
