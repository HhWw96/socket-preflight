#!/usr/bin/env python3
"""Compare filename-sensitive plans with a real, isolated systemd manager."""

import argparse
import hashlib
import json
from pathlib import Path
import platform
import tempfile

from extended_cases import case_path_cases
from verify_case_paths import verify
from verify_extended_systemd import verify_case
from verify_systemd import require_disposable_vm, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--disposable-vm", action="store_true", required=True)
    parser.add_argument("--release-zip", type=Path, required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    require_disposable_vm()
    archive = args.release_zip.resolve(strict=True)
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    if digest != args.sha256:
        raise ValueError("Release archive digest does not match the requested edition")

    with tempfile.TemporaryDirectory(prefix="socket-case-oracle-") as temporary:
        cli = verify(archive, Path(temporary).resolve(strict=True))
    passed = True
    trials = 0
    with args.report.open("x", encoding="utf-8") as out:
        def emit(row):
            print(json.dumps(row), file=out, flush=True)

        emit({"archive_sha256": digest, "systemd": run("systemctl", "--version").stdout.splitlines()[0],
              "os": platform.freedesktop_os_release(), "kernel": platform.release()})
        for case in case_path_cases():
            result = verify_case(case)
            actual = cli["checks"][case.name]
            same = all(
                actual["units"][unit]["drop_ins"] == selected
                and actual["units"][unit]["listeners"] == listeners
                for unit, selected, listeners in zip(case.units, result["selected"], result["endpoints"], strict=True)
            )
            ok = same and result["merge_pass"] and result["verify_exit"] == 0 and all(
                attempt["pass"] for attempt in result["attempts"]
            )
            trials += len(result["attempts"])
            passed = passed and ok
            emit({"name": case.name, "cli": actual, "oracle": result, "pass": ok})
        emit({"scenarios": len(tuple(case_path_cases())), "attempts": trials, "pass": passed})
    print(f"systemd filename cases: {trials} attempts, pass={passed}")
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
