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
    def script(tool, *params, code=0):
        p = subprocess.run([sys.executable, root / tool, *params], cwd=root,
                           capture_output=True, timeout=75)
        assert p.returncode == code, (tool, params, p.returncode, p.stdout[:500], p.stderr[:500])

    def package(plan, name):
        path = root / name
        script("package_deployment.py", "--plan", plan, "--output", path)
        return path

    source = package(bad, "original.zip")
    target = package(fix, "repair.zip")

    def gate(name, proposal, expected, *extra, original=source):
        folder = root / name
        script("repair_gate.py", "--original", original, "--proposed", proposal,
               "--unit", "next.socket", "--cli", cli, "--out", folder, *extra, code=expected)
        assert (folder / "would-deploy.json").exists() == (expected == 0), name
        checks[name] = expected
        return folder

    passed = gate("automatic-recheck", target, 0)
    proof = json.loads((passed / "comparison.json").read_bytes())
    receipt = json.loads((passed / "receipt.json").read_bytes())
    marker = json.loads((passed / "would-deploy.json").read_bytes())
    assert proof["analysis"]["status"] == "verified"
    assert proof["proposed_sha256"] == receipt["bundle_sha256"] == marker["bundle_sha256"]
    assert proof["tool_sha256"] == receipt["cli_sha256"] == marker["cli_sha256"]
    for folder in (gate("same-conflict", source, 1),
                   gate("no-recreation", package(sample / "missing-recreation.json", "pending.zip"), 2),
                   gate("no-proof", target, 2, original=target)):
        assert not (folder / "receipt.json").exists()
    script("deployment_pipeline.py", "release", "--bundle", target, "--cli", cli,
           "--receipt", passed / "comparison.json", "--marker", root / "wrong.json", code=3)
    assert not (root / "wrong.json").exists()
    checks["comparison-is-not-a-receipt"] = 3
    pause = sample / "pause.json"
    for label, extras, status in [
        ("no-allowance", [], "unverified"),
        ("partial-allowance", ["--allow-interruption", "next.socket"], "unverified"),
        ("review", ["--allow-interruption", "legacy.socket,next.socket"], "review_required"),
    ]:
        result = subprocess.run(["node", cli, "repair", "--original", bad, "--proposed", pause,
                                 "--unit", "next.socket", "--strategy", *extras, "--json"],
                                cwd=root, timeout=30, capture_output=True)
        report = json.loads(result.stdout)
        assert report["status"] == status and result.returncode == 2, report
        assert report["affected"] == ["legacy.socket", "next.socket"]
        checks[label] = status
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
