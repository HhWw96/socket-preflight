#!/usr/bin/env python3
"""Build the release from this checkout and verify its package and MoonBit consumer."""

import argparse
import hashlib
import tempfile
import shutil
import json
from pathlib import Path
import subprocess
import sys

from build import ROOT, module_version
from verify_acceptance import read_snapshot, summarize, verify


def run(script, *args):
    subprocess.run([sys.executable, ROOT / "scripts" / script, *args],
                   cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--moon", help="MoonBit executable path")
    parser.add_argument("--report-dir", type=Path, default=ROOT / "_build/source-validation")
    args = parser.parse_args()
    reports = args.report_dir.resolve()
    reports.mkdir(parents=True, exist_ok=True)
    compiler = ["--moon", args.moon] if args.moon else []
    run("build.py", *compiler)
    archive = ROOT / "dist" / f"socket-preflight-v{module_version()}.zip"
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    wrong = ("f" if digest[0] != "f" else "e") + digest[1:]
    for invalid in (wrong, digest[:16], "z" * 64):
        try:
            read_snapshot(archive, invalid)
        except ValueError:
            continue
        raise AssertionError("Accepted an incorrect or malformed SHA-256")
    # Never mix stale per-suite reports with the current build.
    with tempfile.TemporaryDirectory(prefix="spf-source-") as tmp:
        current = Path(tmp).resolve(strict=True)
        result = verify(archive, digest, current)
        for mixed_digest, mixed_cli in ((wrong, result["cli_sha256"]), (digest, wrong)):
            try:
                summarize(current, mixed_digest, module_version(), mixed_cli)
            except ValueError:
                continue
            raise AssertionError("Accepted reports from different release or CLI bytes")
        repair = current / "repair-checks.json"
        original = repair.read_bytes()
        for key in ("cli_sha256", "archive_sha256", "checks"):
            changed = json.loads(original)
            if key == "checks":
                changed[key]["changed-clear-zip"] = 0
            else:
                changed[key] = wrong
            repair.write_text(json.dumps(changed), encoding="utf-8")
            try:
                summarize(current, digest, module_version(), result["cli_sha256"])
            except ValueError as error:
                assert "repair evidence" in str(error)
            else:
                raise AssertionError("Accepted mismatched repair report")
            finally:
                repair.write_bytes(original)
        for path in current.glob("*.json"):
            shutil.copyfile(path, reports / path.name)
    release_report = reports / "release.json"
    run("verify_consumer.py", *compiler)
    if sys.platform == "linux":
        results = json.loads(release_report.read_text(encoding="utf-8"))["cli"]["results"]
        passed = {result["case"] for result in results if result["status"] != "skipped"}
        expected = {"links-are-not-followed", "shared-directory-link-is-never-followed"}
        if not expected <= passed:
            raise SystemExit("Linux validation must exercise both snapshot symlink checks.")


if __name__ == "__main__":
    main()
