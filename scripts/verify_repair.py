#!/usr/bin/env python3
"""Exercise the built CLI on its shipped examples and independent mutations."""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


def exercise(root, cli):
    checks = {}
    sample = root / "examples" / "rollout"
    bad = sample / "bad.json"
    fix = sample / "repair.json"
    template = json.loads(fix.read_bytes())

    def run(name, expected, document, original=bad, unit="next.socket"):
        plan = sample / (name + ".json")
        plan.write_text(json.dumps(document), encoding="utf-8")
        p = subprocess.run(["node", cli, "repair", "--original", original, "--proposed", plan,
                            "--unit", unit, "--json"], cwd=root, capture_output=True, timeout=30)
        assert p.returncode == expected, (name, p.returncode, p.stderr[:300], p.stdout[:500])
        result = json.loads(p.stdout)
        assert result["exit_code"] == expected
        checks[name] = result["status"]
        return result

    verified = run("equivalent-goal", 0, template)
    assert verified["status"] == "verified" and verified["complete"]
    assert verified["stages"][0]["resolved"][0]["port"] == 45391
    candidate = template["candidate"]
    missing = run("missing-recreation", 2, dict(template, candidate={
        k: v for k, v in candidate.items() if k != "rebind_units"}))
    assert missing["timeline"][-1]["pending"][0]["since"] == "candidate"
    run("changed-goal", 2, dict(template, candidate=dict(candidate, root="temporary")))
    run("removed-transition", 2, dict(template, checkpoints=[]))
    run("lost-participant", 2, dict(template, checkpoints=[dict(template["checkpoints"][0],
                                                               units=["next.socket"])]))
    run("wrong-unit", 2, template, unit="legacy.socket")
    run("changed-policy", 2, dict(template, policy="require-clear"))
    run("no-source-conflict", 2, template, original=fix)
    run("still-conflicting", 1, json.loads(bad.read_bytes()))
    run("invalid-plan", 3, dict(template, invalid_field=True))
    return checks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("archive", type=Path)
    ap.add_argument("--report", required=True, type=Path)
    args = ap.parse_args()
    archive = args.archive.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="repair-") as tmp:
        root = Path(tmp).resolve(strict=True)
        with zipfile.ZipFile(archive) as release:
            release.extractall(root)
        checks = exercise(root, root / (archive.stem + ".cjs"))
    proof = {"archive_sha256": hashlib.sha256(archive.read_bytes()).hexdigest(), "checks": checks}
    args.report.write_text(json.dumps(proof, indent=2) + "\n", encoding="utf-8")
    print(len(checks), "repair checks passed")


if __name__ == "__main__":
    main()
