#!/usr/bin/env python3
"""Verify literal systemd file names on the filesystem used by the CLI."""

import argparse
import hashlib
import json
from pathlib import Path
import platform
import subprocess
import tempfile
import zipfile

from extended_cases import ADMIN, VENDOR, PAIR, case_path_cases, listener
from release_version import package_version
from verify_cli import put


def verify(archive, workspace):
    with zipfile.ZipFile(archive) as bundle:
        entry, = [name for name in bundle.namelist() if name.endswith(".cjs")]
        cli = workspace / entry
        cli.write_bytes(bundle.read(entry))
    version = subprocess.check_output(["node", cli, "--version"], encoding="utf-8").strip()
    assert version == f"SocketPreflight {cli.stem.removeprefix('socket-preflight-')}"

    marker = workspace / "CaseSensitivity"
    marker.write_text("probe", encoding="ascii")
    case_sensitive = not (workspace / "casesensitivity").exists()
    marker.unlink()
    print(f"Snapshot filename case-sensitive: {case_sensitive}", flush=True)
    checks = {}

    def run(*args, code):
        proc = subprocess.run(["node", cli, *args, "--json"], cwd=workspace,
                              capture_output=True, encoding="utf-8", timeout=30)
        result = json.loads(proc.stdout)
        assert proc.returncode == code == result["exit_code"], (args, proc.returncode, result)
        return result

    def scan(root, units, code):
        return run("scan", "--root", str(root), "--ipv6", "enabled", *units, code=code)

    def inspect_case(name, files, units, selected, endpoints, code):
        root = workspace / name
        for relative, data in files.items():
            put(root, relative, data)
        report = scan(root, units, code)
        assert not report["issues"] and report["conflict_count"] == code
        by_name = {unit["name"]: unit for unit in report["units"]}
        for unit, paths, expected in zip(units, selected, endpoints, strict=True):
            result = by_name[unit]
            assert not result["issues"], result
            assert result["plan"]["fragment"] == VENDOR + unit, result
            assert result["plan"]["drop_ins"] == list(paths), result
            assert [entry["endpoint"] for entry in result["comparable_listeners"]] == list(expected), result
        for conflict in report["conflicts"]:
            for side in ("first", "second"):
                source = conflict[side]["setting"]["source"]
                assert files[source["path"]].splitlines()[source["line"] - 1].startswith("ListenStream=")
        checks[name] = {"exit_code": code, "units": {unit: {
            "fragment": by_name[unit]["plan"]["fragment"],
            "drop_ins": by_name[unit]["plan"]["drop_ins"],
            "listeners": [entry["endpoint"] for entry in by_name[unit]["comparable_listeners"]],
        } for unit in units}}
        return root

    for case in case_path_cases():
        inspect_case(case.name, case.files, case.units, case.selected, case.endpoints,
                     int(case.outcome == "conflict"))

    base = {VENDOR + unit: listener("127.0.0.1") for unit in PAIR}
    after = listener("127.0.0.1", reset=True, port=45392)
    for index, path in enumerate((
        "Etc/systemd/system/public.socket",
        "etc/Systemd/system/public.socket",
        "etc/systemd/System/public.socket",
        ADMIN + "Socket.d/20-site.conf",
    )):
        inspect_case(f"ancestor-case-{index}", {**base, path: after}, PAIR, ((), ()),
                     (("127.0.0.1:45391",), ("127.0.0.1:45391",)), 1)

    root = workspace / "fragment-case"
    inventory = run("inventory", "--root", str(root), code=0)
    names = sorted(item["name"] for item in inventory["candidates"])
    assert names == ["Public.socket", "admin.socket", "public.socket"], names
    checks["inventory-distinct-case"] = {"exit_code": 0, "names": names}
    missing = scan(root, ("PUBLIC.socket",), 3)
    assert missing["units"][0]["issues"][0]["code"] == "missing_fragment"
    checks["missing-exact-name"] = {"exit_code": 3}
    baseline = workspace / "baseline"
    put(baseline, VENDOR + PAIR[0], base[VENDOR + PAIR[0]])
    put(baseline, VENDOR + PAIR[1], after)
    comparison = run("compare", "--baseline", str(baseline), "--candidate", str(root),
                     "--ipv6", "enabled", *PAIR, code=1)
    assert comparison["complete"] and len(comparison["new_conflicts"]) == 1
    checks["compare-literal-case"] = {"exit_code": 1, "new_conflicts": 1}

    if package_version(cli) >= (0, 1, 3):
        stage = workspace / "deployment" / "Retained" / "Stage"
        stage.mkdir(parents=True)
        plan_file = workspace / "case-plan.json"
        plan = {"schema_version": 2, "environment": {"ipv6": "enabled", "bindv6only": "0"},
                "baseline": {"root": ".", "units": []}, "candidate": {"root": ".", "units": []},
                "checkpoints": []}
        for label, directory, code in (
            ("stage-relative-exact", "deployment/Retained/Stage", 0),
            ("stage-absolute-exact", str(stage), 0),
            ("stage-relative-wrong-ancestor", "deployment/retained/Stage", 3),
            ("stage-relative-wrong-leaf", "deployment/Retained/stage", 3),
            ("stage-absolute-wrong-leaf", str(stage.with_name("stage")), 3),
        ):
            plan["candidate"]["root"] = directory
            plan_file.write_text(json.dumps(plan), encoding="utf-8")
            result = run("rollout", "--plan", str(plan_file), code=code)
            if code:
                assert "Stage root" in result["issues"][0]["message"], result
            checks[label] = {"exit_code": code}
        plan["candidate"]["root"] = "."
        plan["checkpoints"] = [{"name": "verify", "root": "deployment/retained/Stage", "units": []}]
        plan_file.write_text(json.dumps(plan), encoding="utf-8")
        rejected = run("rollout", "--plan", str(plan_file), code=3)
        assert "verify: Stage root" in rejected["issues"][0]["message"]
        checks["checkpoint-root-spelling"] = {"exit_code": 3}
        run("rollout", "--plan", str(plan_file.with_name("Case-plan.json")), code=3)
        checks["plan-file-spelling"] = {"exit_code": 3}

    if package_version(cli) >= (0, 1, 5):
        wrong_root = root.with_name(root.name.upper())
        scan(wrong_root, PAIR, 3)
        checks["scan-root-spelling"] = {"exit_code": 3}
        run("inventory", "--root", str(wrong_root), code=3)
        checks["inventory-root-spelling"] = {"exit_code": 3}
        run("compare", "--baseline", str(baseline), "--candidate", str(wrong_root),
            "--ipv6", "enabled", *PAIR, code=3)
        checks["compare-root-spelling"] = {"exit_code": 3}
        parent = workspace / "PlanDirectory"
        parent.mkdir()
        nested_plan = parent / plan_file.name
        plan["checkpoints"] = []
        nested_plan.write_text(json.dumps(plan), encoding="utf-8")
        run("rollout", "--plan", str(nested_plan), code=0)
        run("rollout", "--plan", str(parent.with_name("plandirectory") / nested_plan.name), code=3)
        checks["plan-parent-spelling"] = {"exit_code": 3}

    if case_sensitive:
        siblings = workspace / "case-distinct-siblings"
        names = ("Peer.socket", "peer.socket")
        for unit in names:
            put(siblings, VENDOR + unit, listener("127.0.0.1"))
        result = scan(siblings, names, 1)
        assert result["conflict_count"] == 1
        assert {u["plan"]["fragment"] for u in result["units"]} == {VENDOR + name for name in names}
        checks["case-distinct-siblings"] = {"exit_code": 1, "fragments": sorted(VENDOR + name for name in names)}

    return {"version": version, "archive_sha256": hashlib.sha256(archive.read_bytes()).hexdigest(),
            "host": platform.platform(), "case_sensitive": case_sensitive, "checks": checks}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--work-dir", type=Path, help="Choose the filesystem that holds the fixtures")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="socket-case-", dir=args.work_dir) as temporary:
        results = verify(args.archive.resolve(strict=True), Path(temporary).resolve(strict=True))
    if args.report:
        args.report.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(f"{len(results['checks'])} literal-path checks passed", flush=True)


if __name__ == "__main__":
    main()
