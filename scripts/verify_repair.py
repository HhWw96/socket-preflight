#!/usr/bin/env python3
"""Exercise the built CLI on its shipped examples and independent mutations."""

import argparse
import hashlib
import json
import shutil
from io import BytesIO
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
    # Keep the packaged reference intact for the later handoff checks.
    shutil.copytree(sample / "temporary", sample / "edited")
    override = sample / "edited/usr/lib/systemd/system/next.socket"
    shifted = "# moved\n" + override.read_text(encoding="utf-8").rstrip() + "\n"
    altered = dict(template, checkpoints=[dict(template["checkpoints"][0], root="edited")])
    for name, extra, code in [
        ("moved-lines", "", 0),
        ("added-listener", "ListenStream=127.0.0.1:45393\n", 2),
        ("duplicate-listener", "ListenStream=127.0.0.1:45392\n", 2),
        ("uncovered-socket", "ListenStream=/tmp/demo.sock\n", 2),
    ]:
        override.write_text(shifted + extra, encoding="utf-8")
        result = run(name, code, altered)
        if name == "uncovered-socket":
            assert not result["complete"]
    run("recreated-inactive-unit", 3, dict(template, candidate=dict(candidate, rebind_units=["legacy.socket"])))
    run("duplicate-recreation", 3, dict(template, candidate=dict(candidate, rebind_units=["next.socket"] * 2)))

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
    choice = package(pause, "pause.zip")
    strategy = ["--strategy", "--allow-interruption", "legacy.socket,next.socket"]
    review = gate("review-only", choice, 2, *strategy)
    assert not (review / "receipt.json").exists()
    key = json.loads((review / "comparison.json").read_bytes())["review_id"]
    confirm = strategy + ["--accept", key]
    approved = gate("confirmed", choice, 0, *confirm)
    assert json.loads((approved / "selection.json").read_bytes())["review_id"] == key
    assert json.loads((approved / "would-deploy.json").read_bytes())["bundle_sha256"] == hashlib.sha256(choice.read_bytes()).hexdigest()
    wrong = gate("not-reviewed", choice, 3, *strategy, "--accept", "0" * 64)
    assert not (wrong / "receipt.json").exists()
    gate("changed-allowance", choice, 3, "--strategy", "--allow-interruption", "next.socket", "--accept", key)
    gate("unexpected-strict-selection", target, 3, "--accept", key)
    # The two alternatives have identical effective plans and both pass
    # the ordinary gate. Whitespace alone changes the selected artifact.
    copy = sample / "same-plan.json"
    copy.write_bytes(pause.read_bytes() + b"\n")
    other = package(copy, "also-clear.zip")
    script("gate_bundle.py", "--bundle", other, "--cli", cli, "--report", root / "also-clear.json")
    swapped = gate("changed-clear-zip", other, 3, *confirm)
    assert not (swapped / "receipt.json").exists()
    altered = root / "changed.cjs"
    altered.write_bytes(cli.read_bytes() + b"\n")
    script("repair_gate.py", "--original", source, "--proposed", choice, "--unit", "next.socket",
           "--cli", altered, "--out", root / "changed-tool", *confirm, code=3)
    assert not (root / "changed-tool" / "receipt.json").exists()
    checks["changed-tool"] = 3
    return checks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("archive", type=Path)
    ap.add_argument("--report", required=True, type=Path)
    ap.add_argument("--sha256", help="Expected release digest before any example runs")
    ap.add_argument("--observations", type=Path)
    args = ap.parse_args()
    archive = args.archive.resolve(strict=True)
    data = archive.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if args.sha256 is not None and digest != args.sha256.lower():
        raise ValueError("Wrong release digest")
    with tempfile.TemporaryDirectory(prefix="repair-") as tmp:
        root = Path(tmp).resolve(strict=True)
        with zipfile.ZipFile(BytesIO(data)) as release:
            release.extractall(root)
        cli = root / (archive.stem + ".cjs")
        cli_digest = hashlib.sha256(cli.read_bytes()).hexdigest()
        checks = exercise(root, cli)
        if args.observations:
            evidence = args.observations
            evidence.mkdir()
            cases = {"automatic-recheck": 0, "review-only": 2, "confirmed": 0,
                     "changed-clear-zip": 3, "comparison-is-not-a-receipt": 3}
            for case, code in cases.items():
                assert checks[case] == code
                target = evidence / case
                target.mkdir()
                for path in (root / case).glob("*.json"):
                    shutil.copyfile(path, target / path.name)
                if case == "comparison-is-not-a-receipt":
                    shutil.copyfile(root / "automatic-recheck/comparison.json", target / "rejected.json")
                if case == "changed-clear-zip":
                    shutil.copyfile(root / "also-clear.json", target / "independent-pass.json")
                allowed = (target / "would-deploy.json").exists()
                assert allowed == (code == 0)
                row = {"case": case, "exit_code": checks[case], "archive_sha256": digest,
                       "would_deploy": allowed, "fixture_rehearsal": True}
                (target / "outcome.json").write_text(json.dumps(row, indent=2), encoding="utf-8")
    proof = {"archive_sha256": digest, "cli_sha256": cli_digest, "checks": checks}
    args.report.write_text(json.dumps(proof, indent=2) + "\n", encoding="utf-8")
    print(len(checks), "repair checks passed")


if __name__ == "__main__":
    main()
