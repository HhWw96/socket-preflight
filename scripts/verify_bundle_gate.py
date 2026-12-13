#!/usr/bin/env python3
"""Exercise the distributed ZIP gate and its receipts on both host platforms."""

import argparse
import hashlib
import json
import os
from release_version import package_version
from pathlib import Path
import platform
import stat
import subprocess
import sys
import tempfile
import warnings
import zipfile


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def verify_summaries(script, receipts):
    expectations = {
        "bad": ("Conflicts blocked", "transition", "TCP 9090", "cockpit.socket:7", "20-move-port.conf:3"),
        "fixed": ("Passed", "Coverage                complete"),
        "stage-rebind-unverified-blocks": ("Coverage incomplete", "[unverified_rebind]", "candidate:"),
        "receipt-retains-conflict-with-unverified-candidate": (
            "Conflicts blocked", "TCP 9090", "Coverage                incomplete", "[unverified_rebind]"),
        "parent_plan_root": ("Input error", "exit code `3`"),
    }
    results = {}
    for name, expected in expectations.items():
        receipt = receipts / f"{name}.json"
        summary = subprocess.check_output([sys.executable, "-X", "utf8", script, receipt],
                                          encoding="utf-8", timeout=15)
        assert all(piece in summary for piece in expected), (name, summary)
        detail = json.loads(receipt.read_text(encoding="utf-8"))
        assert detail["bundle_sha256"] in summary and detail["cli_sha256"] in summary
        results[name] = summary

    detail = json.loads((receipts / "bad.json").read_text(encoding="utf-8"))
    first = detail["rollout"]["transition"]["new_conflicts"][0]["first"]
    first["setting"]["source"]["path"] = "vendor/<socket>.socket"
    markup = receipts / "markup-source.json"
    markup.write_text(json.dumps(detail), encoding="utf-8")
    rendered = subprocess.check_output([sys.executable, "-X", "utf8", script, markup],
                                       encoding="utf-8", timeout=15)
    assert "vendor/&lt;socket&gt;.socket:7" in rendered and "<socket>" not in rendered
    return results


def verify_plan_packaging(pack, workspace, inputs, run, checks, version):
    def package(mode, source, output, expected=0):
        proc = subprocess.run([sys.executable, pack, mode, source, "--output", output],
                              capture_output=True, timeout=30)
        assert proc.returncode == expected, (proc.stdout, proc.stderr, output)
        if expected == 0:
            assert proc.stdout.decode().strip() == sha(output)
        return proc

    for case, code in (("bad", 1), ("fixed", 0)):
        source = workspace / f"selected-source-{case}"
        with zipfile.ZipFile(inputs / f"debian-{case}.zip") as sample:
            sample.extractall(source)
            metadata = {name: sample.read(name) for name in sample.namelist()
                        if name == "provenance.json" or name.startswith("notices/") and not name.endswith("/")}
        plan_file = source / "upgrade.json"
        plan_bytes = (source / "plan.json").read_bytes()
        plan_file.write_bytes(plan_bytes)
        unrelated = source / "build-output.bin"
        with unrelated.open("wb") as f:
            f.truncate(65 * 1024 * 1024 if case == "bad" else 64)
        if case == "bad":
            oversized = workspace / "whole-workspace.zip"
            result = package("--input", source, oversized, 3)
            assert b"expanded-size limit" in result.stderr and not oversized.exists()

        # The artifact can sit next to the plan in a normal build directory.
        artifact = source / "deployment.zip"
        package("--plan", plan_file, artifact)
        with zipfile.ZipFile(artifact) as archive:
            assert archive.read("plan.json") == plan_bytes
            allowed = {"before", "overlap", "after"}
            if version >= (0, 1, 7):
                allowed.update({"notices", "provenance.json"})
                assert metadata and set(metadata) <= set(archive.namelist())
                assert all(archive.read(name) == data for name, data in metadata.items())
            assert all(name == "plan.json" or name.split("/", 1)[0] in allowed
                       for name in archive.namelist())
        receipt = run(f"plan-zip-{case}", artifact, code)
        if code:
            finding, = receipt["rollout"]["transition"]["new_conflicts"]
            assert finding["port"] == 9090
            assert {
                (Path(finding[side]["setting"]["source"]["path"]).name,
                 finding[side]["setting"]["source"]["line"])
                for side in ("first", "second")
            } == {("cockpit.socket", 7), ("20-move-port.conf", 3)}
        else:
            assert receipt["rollout"]["complete"]
        duplicate = source / "deployment-repeat.zip"
        package("--plan", plan_file, duplicate)
        assert artifact.read_bytes() == duplicate.read_bytes()
        package("--plan", plan_file, artifact, 3)
        assert artifact.read_bytes() == duplicate.read_bytes()
        inside = source / "before/generated.zip"
        package("--plan", plan_file, inside, 3)
        assert not inside.exists()
        if version >= (0, 1, 7):
            inside_notice = source / "notices/generated.zip"
            package("--plan", plan_file, inside_notice, 3)
            assert not inside_notice.exists()
            checks["plan-zip-preserves-licenses-" + case] = {"pass": True}

    original = json.loads(plan_bytes)
    empty = source / "before/retired"
    empty.mkdir()
    named = {
        "schema_version": 2, "environment": original["environment"],
        "baseline": original["baseline"], "candidate": original["candidate"],
        "checkpoints": [{"name": "repeated", **original["baseline"]},
                        {"name": "retired", "root": "before/retired", "units": []}],
    }
    plan_file.write_text(json.dumps(named), encoding="utf-8")
    staged = workspace / "selected-stages.zip"
    package("--plan", plan_file, staged)
    with zipfile.ZipFile(staged) as archive:
        members = archive.namelist()
        assert members.count("before/") == members.count("before/retired/") == 1
    run("plan-zip-repeated-and-nested-roots", staged, 0)

    rejected = workspace / "selected-invalid.zip"
    for root in ("before/nonexistent", "../outside", "."):
        plan_file.write_text(json.dumps({**named, "candidate": {"root": root, "units": []}}), encoding="utf-8")
        package("--plan", plan_file, rejected, 3)
        assert not rejected.exists()
    plan_file.write_text(json.dumps(named).replace('"schema_version": 2,',
                         '"schema_version": 2, "schema_version": 2,'), encoding="utf-8")
    package("--plan", plan_file, rejected, 3)
    assert not rejected.exists()
    checks["plan-zip-paths-and-no-overwrite"] = {"pass": True}

    if version >= (0, 1, 3):
        for stage in ("Before", "before/Retired", "BEFORE/retired"):
            plan_file.write_text(json.dumps({**named, "candidate": {"root": stage, "units": []}}), encoding="utf-8")
            package("--plan", plan_file, rejected, 3)
            assert not rejected.exists()
        plan_file.write_text(json.dumps(named), encoding="utf-8")
        package("--plan", plan_file.with_name("Upgrade.json"), rejected, 3)
        assert not rejected.exists()
        checks["plan-zip-literal-name-validation"] = {"pass": True}
    if version >= (0, 1, 5):
        alias = source.with_name(source.name.upper())
        for mode, path in (("--input", alias), ("--plan", alias / plan_file.name)):
            result = package(mode, path, rejected, 3)
            assert b"exact spelling" in result.stderr and not rejected.exists()
        checks["package-input-root-spelling"] = {"pass": True}

    link = source / "linked-stage"
    try:
        link.symlink_to(source / "before", target_is_directory=True)
    except OSError:
        if sys.platform == "linux":
            raise
        checks["plan-zip-link-component"] = {"status": "skipped"}
    else:
        plan_file.write_text(json.dumps({**named, "candidate": {
            "root": "linked-stage/retired", "units": []}}), encoding="utf-8")
        package("--plan", plan_file, rejected, 3)
        assert not rejected.exists()
        checks["plan-zip-link-component"] = {"pass": True}


def verify(release, inputs):
    checks = {}
    with tempfile.TemporaryDirectory(prefix="socket gate test ") as work:
        root = Path(work).resolve(strict=True)
        tool = root / "tool"
        tool.mkdir()
        with zipfile.ZipFile(release) as archive:
            assert not archive.testzip()
            entry, = [name for name in archive.namelist() if name.endswith(".cjs")]
            assert Path(entry).name == entry
            cli = tool / entry
            cli.write_bytes(archive.read(entry))
            gate = tool / "gate_bundle.py"
            gate.write_bytes(archive.read(gate.name))
            pack = tool / "package_deployment.py"
            if pack.name in archive.namelist():
                pack.write_bytes(archive.read(pack.name))
            summary = tool / "summarize_receipt.py"
            if package_version(entry) >= (0, 0, 26):
                summary.write_bytes(archive.read(summary.name))
        cli_hash = sha(cli)

        def run(name, bundle, expected):
            digest = sha(bundle)
            report = root / f"{name}.json"
            result = subprocess.run([sys.executable, gate, "--bundle", bundle,
                                     "--cli", cli, "--report", report], capture_output=True, timeout=40)
            assert result.returncode == expected, (name, result.stderr, result.returncode)
            detail = json.loads(report.read_text())
            assert detail["exit_code"] == expected
            assert detail["bundle_sha256"] == digest and detail["cli_sha256"] == cli_hash
            assert digest == sha(bundle) and cli_hash == sha(cli)
            checks[name] = detail
            return detail

        bad = inputs / "debian-bad.zip"
        fixed = inputs / "debian-fixed.zip"
        if package_version(entry) >= (0, 0, 28):
            verify_plan_packaging(pack, root, inputs, run, checks, package_version(entry))
        result = run("bad", bad, 1)
        finding, = result["rollout"]["transition"]["new_conflicts"]
        assert finding["code"] == "dual_stack_overlap"
        assert finding["first"]["setting"]["source"]["path"] == "usr/lib/systemd/system/cockpit.socket"
        assert finding["first"]["setting"]["source"]["line"] == 7
        assert finding["second"]["setting"]["source"]["line"] == 3
        assert not result["rollout"]["candidate"]["new_conflicts"]
        assert run("fixed", fixed, 0)["rollout"]["complete"]

        if pack.is_file():
            def package(source, output, expected):
                result = subprocess.run([sys.executable, pack, "--input", source,
                                         "--output", output], capture_output=True, timeout=30)
                assert result.returncode == expected, (result.stdout, result.stderr)
                return result

            source = root / "prepared"
            with zipfile.ZipFile(fixed) as archive:
                archive.extractall(source)
            (source / "empty").mkdir()
            first, second = root / "repacked.zip", root / "repacked-again.zip"
            assert package(source, first, 0).stdout.decode().strip() == sha(first)
            os.utime(source / "plan.json", (1_700_000_000, 1_700_000_000))
            package(source, second, 0)
            assert first.read_bytes() == second.read_bytes()
            with zipfile.ZipFile(first) as archive:
                assert "empty/" in archive.namelist()
            assert run("repacked-fixed", first, 0)["rollout"]["complete"]
            package(source, first, 3)
            assert first.read_bytes() == second.read_bytes()
            checks["package-repeatable-and-no-overwrite"] = {"pass": True}
            plan_path = source / "plan.json"
            plan = json.loads(plan_path.read_text(encoding="utf-8"))
            plan["candidate"]["root"] = "missing"
            plan_path.write_text(json.dumps(plan), encoding="utf-8")
            missing_root = root / "missing-root.zip"
            package(source, missing_root, 3)
            assert not missing_root.exists()
            checks["package-validates-stage-roots"] = {"pass": True}

        with zipfile.ZipFile(bad) as archive:
            entries = {name: archive.read(name) for name in archive.namelist()}
        plan = json.loads(entries["plan.json"])

        def variant(name, extra=(), updated_plan=None, expected=3):
            target = root / f"{name}.zip"
            with zipfile.ZipFile(target, "w") as archive:
                for key, value in entries.items():
                    archive.writestr(key, json.dumps(updated_plan) if key == "plan.json" and updated_plan is not None else value)
                for entry, content in extra:
                    with warnings.catch_warnings():
                        warnings.simplefilter("ignore", UserWarning)
                        archive.writestr(entry, content)
            return run(name, target, expected)

        if package_version(entry) >= (0, 0, 17):
            multistage = {key: value for key, value in plan.items() if key != "transition"}
            multistage["schema_version"] = 2
            multistage["checkpoints"] = [{"name": "during", **plan["transition"]}]
            result = variant("named-checkpoint-deployment-bundle", updated_plan=multistage, expected=1)
            assert result["rollout"]["checkpoints"][0]["result"]["new_conflicts"][0]["port"] == 9090
            if package_version(entry) >= (0, 0, 18):
                carried = {**multistage, "baseline": plan["transition"]}
                variant("default-policy-allows-existing-conflict", updated_plan=carried, expected=0)
                strict = variant("strict-policy-blocks-existing-conflict",
                                 updated_plan={**carried, "policy": "require-clear"}, expected=1)
                assert strict["rollout"]["status"] == "conflict"
                comparison = strict["rollout"]["checkpoints"][0]["result"]
                assert comparison["existing_conflicts"] and not comparison["new_conflicts"]
            multistage["checkpoints"][0]["root"] = "../outside"
            rejected = variant("checkpoint-root-stays-inside-bundle", updated_plan=multistage)
            assert rejected["rollout"] is None

        if package_version(entry) >= (0, 0, 24):
            units = ["v4.socket", "v6.socket"]
            stage = {"root": "target", "units": units}
            scope = {"schema_version": 2, "checkpoints": [],
                     "environment": {"ipv6": "enabled", "bindv6only": "1"},
                     "baseline": stage, "policy": "require-clear",
                     "candidate": {**stage, "environment": {"ipv6": "enabled", "bindv6only": "0"}}}
            snapshots = [
                ("target/usr/lib/systemd/system/v4.socket", b"[Socket]\nListenStream=127.0.0.1:45397\n"),
                ("target/usr/lib/systemd/system/v6.socket", b"[Socket]\nListenStream=[::]:45397\n"),
            ]
            missing = variant("stage-rebind-unverified-blocks", snapshots, scope, expected=2)
            assert missing["rollout"]["issues"][0]["code"] == "unverified_rebind"
            scope["candidate"]["rebind_all"] = True
            conflict = variant("stage-rebind-confirmed-detects-conflict", snapshots, scope, expected=1)
            assert conflict["rollout"]["candidate"]["new_conflicts"][0]["port"] == 45397
            if package_version(entry) >= (0, 0, 25):
                staged = {key: value for key, value in plan.items() if key != "transition"}
                staged.update(schema_version=2, checkpoints=[{"name": "overlap", **plan["transition"]}],
                              candidate={**plan["candidate"], "environment": {
                                  "ipv6": "enabled", "bindv6only": "1"}})
                mixed = variant("receipt-retains-conflict-with-unverified-candidate",
                                updated_plan=staged, expected=1)["rollout"]
                assert not mixed["complete"] and mixed.get("candidate") is None
                assert mixed["checkpoints"][0]["result"]["new_conflicts"][0]["port"] == 9090
                assert mixed["issues"][0]["code"] == "unverified_rebind"

        variant("unmodelled_environment", updated_plan={
            **plan, "environment": {"ipv6": "enabled", "bindv6only": "unknown"}}, expected=2)
        variant("escape_member", [("../escaped", b"test")])
        assert not (root / "escaped").exists()
        variant("case_fold_directory", [("Before/test.txt", b"test")])
        if package_version(entry) >= (0, 1, 3):
            variant("case-mismatched-stage-root", updated_plan={
                **plan, "candidate": {**plan["candidate"], "root": plan["candidate"]["root"].upper()},
            })
            from runpy import run_path
            materialized = run_path(str(gate))["verify_materialized_paths"]
            image = root / "materialized-test"
            image.mkdir()
            (image / "Snapshot").write_bytes(b"fixture")
            materialized(image, {"snapshot": ("Snapshot", False)})
            try:
                materialized(image, {"snapshot": ("snapshot", False)})
            except ValueError:
                checks["materialized-literal-paths"] = {"pass": True}
            else:
                raise AssertionError("A materialized spelling mismatch was accepted")
        if package_version(entry) >= (0, 1, 5):
            for label, artifact, executable in (
                ("gate-bundle-root-spelling", bad.with_name(bad.name.upper()), cli),
                ("gate-cli-root-spelling", bad, cli.with_name(cli.name.upper())),
            ):
                receipt = root / f"{label}.json"
                process = subprocess.run([sys.executable, gate, "--bundle", artifact, "--cli", executable,
                                          "--report", receipt], capture_output=True, timeout=40)
                detail = json.loads(receipt.read_bytes())
                assert process.returncode == detail["exit_code"] == 3 and detail["rollout"] is None
                assert "exact spelling" in detail["error"], detail
                checks[label] = {"pass": True}
            from extended_cases import case_path_cases
            for case in case_path_cases():
                source = root / f"literal-deployment-{case.name}"
                (source / "before").mkdir(parents=True)
                for relative, content in case.files.items():
                    file = source / "after" / relative
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.write_text(content, encoding="utf-8")
                plan_file = source / "plan.json"
                plan_file.write_text(json.dumps({
                    "schema_version": 2, "policy": "require-clear",
                    "environment": {"ipv6": "enabled", "bindv6only": "0"},
                    "baseline": {"root": "before", "units": []},
                    "candidate": {"root": "after", "units": list(case.units)}, "checkpoints": [],
                }), encoding="utf-8")
                artifact = root / f"literal-{case.name}.zip"
                subprocess.run([sys.executable, pack, "--plan", plan_file, "--output", artifact],
                               capture_output=True, timeout=30, check=True)
                receipt = run(f"literal-deployment-{case.name}", artifact, int(case.outcome == "conflict"))
                candidate = receipt["rollout"]["candidate"]["candidate"]
                by_name = {u["name"]: u for u in candidate["units"]}
                for unit, selected, endpoints in zip(case.units, case.selected, case.endpoints, strict=True):
                    assert by_name[unit]["plan"]["drop_ins"] == list(selected)
                    assert [x["endpoint"] for x in by_name[unit]["comparable_listeners"]] == list(endpoints)
        variant("duplicate", [("plan.json", entries["plan.json"])])
        variant("type_collision", [("before", b"test")])
        variant("device_name", [("notes/CON.txt", b"test")])
        variant("absolute_plan_root", updated_plan={**plan, "candidate": {**plan["candidate"], "root": "C:/outside"}})
        variant("parent_plan_root", updated_plan={**plan, "candidate": {**plan["candidate"], "root": "../outside"}})
        link = zipfile.ZipInfo("notices/linked")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        variant("link_member", [(link, b"../plan.json")])
        corrupt = root / "corrupt.zip"
        corrupt.write_bytes(b"invalid archive")
        run("corrupt", corrupt, 3)
        if package_version(entry) >= (0, 0, 12):
            broken = root / "broken-member.zip"
            with zipfile.ZipFile(broken, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                archive.writestr("plan.json", entries["plan.json"])
                offset = archive.getinfo("plan.json").header_offset
            content = bytearray(broken.read_bytes())
            size = len("plan.json")
            content[offset + 30 + size] = 0xFF
            broken.write_bytes(content)
            run("broken_member", broken, 3)
        missing = root / "missing" / "report.json"
        process = subprocess.run([sys.executable, gate, "--bundle", fixed, "--cli", cli,
                                  "--report", missing], capture_output=True, timeout=40)
        assert process.returncode == 3 and not missing.exists()
        checks["unwritable_receipt"] = {"exit_code": 3, "stderr": process.stderr.decode("utf-8", "replace").strip()}
        proof = {"host": platform.platform(), "release_sha256": sha(release), "checks": checks}
        if summary.is_file():
            proof["summaries"] = verify_summaries(summary, root)
            if package_version(entry) >= (0, 1, 11):
                assert "Active pairs: 1 total, 1 new, 0 existing, 0 uncertain" in proof["summaries"]["bad"]
                assert "Active pairs: 0 total" in proof["summaries"]["fixed"]
                from runpy import run_path
                capped = json.loads((root / "bad.json").read_bytes())
                capped["rollout"]["candidate"]["baseline"]["conflicts_omitted"] = 20
                assert "Baseline: 20 pairs omitted" in run_path(str(summary))["render"](capped)
                checks["receipt-conflict-totals-and-baseline-cap"] = {"pass": True}
    return proof


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--inputs", type=Path, required=True)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    result = verify(args.release, args.inputs)
    if args.report:
        args.report.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    skipped = sum(check.get("status") == "skipped" for check in result["checks"].values())
    passed = len(result["checks"]) - skipped
    message = f"{passed} bundle gate checks passed"
    if skipped:
        message += f", {skipped} skipped"
    print(message, flush=True)


if __name__ == "__main__":
    main()
