#!/usr/bin/env python3
"""Replay a trusted release against its matching source tag and bind all reports to the ZIP."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

from build import ROOT, module_version


def read_snapshot(archive, expected):
    if not re.fullmatch(r"[0-9a-fA-F]{64}", expected):
        raise ValueError("Expected the full trusted SHA-256 digest")
    with archive.open("rb") as stream:
        content = stream.read(32 * 1024 * 1024 + 1)
    if len(content) > 32 * 1024 * 1024:
        raise ValueError("Release ZIP exceeds 32 MiB")
    if hashlib.sha256(content).hexdigest() != expected.lower():
        raise ValueError("Release SHA-256 mismatch; no archive code has run")
    return content


def summarize(reports, digest, version, cli_digest):
    def load(name):
        return json.loads((reports / (name + ".json")).read_bytes())

    release = load("release")
    licenses, paths, gate, pipeline = map(load, ("licenses", "case-paths", "bundle-gate", "pipeline"))
    cli, rollout = release["cli"], release["rollout"]
    if any(r["archive_sha256"] != digest or r["version"] != "SocketPreflight v" + version
           for r in (cli, rollout, paths)) or any(
               r["release_sha256"] != digest for r in (licenses, gate, pipeline)):
        raise ValueError("Reports refer to different release bytes or versions")
    repair = load("repair-checks")
    handoffs = {"automatic-recheck": 0, "review-only": 2, "confirmed": 0,
                "changed-clear-zip": 3, "comparison-is-not-a-receipt": 3}
    if (repair["archive_sha256"] != digest or repair["cli_sha256"] != cli_digest
            or any(repair["checks"].get(k) != code for k, code in handoffs.items())):
        raise ValueError("Inconsistent repair evidence")
    runs = pipeline["runs"]
    for name, expected in (("bad", 1), ("fixed", 0)):
        receipt = runs[name]["gate"]
        sample = licenses["samples"][f"samples/debian-{name}.zip"]
        if (receipt["bundle_sha256"] != sample["sha256"] or receipt["cli_sha256"] != cli_digest
                or receipt["exit_code"] != expected or receipt["rollout"]["version"] != version):
            raise ValueError("Deployment receipts do not match the audited package")
    if runs["changed_zip"]["exit_code"] != 3:
        raise ValueError("A changed deployment artifact was accepted")
    skipped = [name for name, item in gate["checks"].items() if item.get("status") == "skipped"]
    return {
        "tag": "v" + version, "zip_sha256": digest, "cli_sha256": cli_digest,
        "cli": cli["totals"], "rollout_checks": len(rollout["checks"]),
        "bundle_checks_passed": len(gate["checks"]) - len(skipped), "bundle_skips": skipped,
        "case_sensitive": paths["case_sensitive"], "path_checks": len(paths["checks"]),
        "license_regressions": len(licenses["regressions"]),
        "repair_checks": len(repair["checks"]), "repair_handoffs": handoffs,
        "gate_exit_codes": {name: runs[name]["gate"]["exit_code"] for name in ("bad", "fixed")}
                           | {"changed_zip": runs["changed_zip"]["exit_code"]},
        "report_sha256": {name + ".json": hashlib.sha256((reports / (name + ".json")).read_bytes()).hexdigest()
                          for name in ("release", "licenses", "case-paths", "bundle-gate", "pipeline", "repair-checks")},
    }


def verify(archive, expected, reports):
    if not __debug__ or os.environ.get("PYTHONOPTIMIZE"):
        raise ValueError("Run checks with Python assertions enabled")
    version = module_version()
    stem = "socket-preflight-v" + version
    content = read_snapshot(archive, expected)
    digest = hashlib.sha256(content).hexdigest()
    # Use private, verified bytes for every subprocess, even if the original
    # download is replaced while the checks are running.
    with tempfile.TemporaryDirectory(prefix="spf-replay-") as tmp:
        target = Path(tmp).resolve(strict=True) / (stem + ".zip")
        target.write_bytes(content)
        with zipfile.ZipFile(target) as package:
            if package.namelist().count(stem + ".cjs") != 1:
                raise ValueError("Use the source checkout matching the release version")
            cli_digest = hashlib.sha256(package.read(stem + ".cjs")).hexdigest()
        reports.mkdir(parents=True, exist_ok=True)
        for script, name, flags in (
            ("verify_licenses", "licenses", []),
        ):
            subprocess.run([sys.executable, "-X", "utf8", ROOT / "scripts" / (script + ".py"),
                            target, *flags, "--report", reports / (name + ".json")], cwd=ROOT, check=True)
        tool = ROOT / "_build/js/release/build/cmd/verify/verify.js"
        for suite, name in (("bundle","bundle-gate"), ("pipeline","pipeline")):
            subprocess.run(["node",tool,suite,target,reports / (name+".json")], cwd=ROOT, check=True)
        subprocess.run(["node", tool, "release", target, reports / "release.json"], cwd=ROOT, check=True)
        subprocess.run(["node", tool, "repair", target, reports / "repair-checks.json", digest,
                        reports / "observations"], cwd=ROOT, check=True)
        subprocess.run(["node", ROOT / "_build/js/release/build/cmd/verify/verify.js",
                        "paths", target, reports / "case-paths.json"], cwd=ROOT, check=True)
        result = summarize(reports, digest, version, cli_digest)
        summary = reports / "acceptance.json"
        summary.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
        print(f"Verified {stem}: {digest}", flush=True)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--report-dir", required=True, type=Path)
    args = parser.parse_args()
    try:
        if args.report_dir.exists():
            raise ValueError("Choose a new report directory to avoid mixing or overwriting reports")
        verify(args.release, args.sha256, args.report_dir.resolve())
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        parser.exit(3, f"Acceptance replay failed: {error}\n")


if __name__ == "__main__":
    main()
