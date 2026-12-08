#!/usr/bin/env python3
"""Check an offline deployment ZIP and write an artifact-bound rollout receipt."""

import argparse
import hashlib
import io
import json
from itertools import islice
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import zipfile
import zlib


MAX_ARCHIVE = 32 * 1024 * 1024
MAX_EXPANDED = 64 * 1024 * 1024
MAX_ENTRIES = 4096
MAX_PLAN_BYTES = 256 * 1024
PORTABLE = re.compile(r"[A-Za-z0-9_.+@ -]+")
DEVICE = re.compile(r"CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9]", re.IGNORECASE)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def exact_child(directory, name):
    entries = list(islice(directory.iterdir(), MAX_ENTRIES + 1))
    if len(entries) > MAX_ENTRIES:
        raise ValueError("Snapshot directory exceeds the entry limit")
    for entry in entries:
        if entry.name == name:
            return entry
    raise ValueError(f"Path component does not exist with the exact spelling: {name!r}")


def exact_source(path):
    absolute = Path(os.path.abspath(path))
    current = Path(absolute.anchor)
    for part in absolute.parts[1:]:
        current = exact_child(current, part)
    return current


def read_bounded(path):
    path = exact_source(path)
    with path.open("rb") as source:
        data = source.read(MAX_ARCHIVE + 1)
    if len(data) > MAX_ARCHIVE:
        raise ValueError(f"File exceeds the 32 MiB input limit: {path.name}")
    return data


def safe_parts(name):
    parts = name.split("/")
    if len(name) > 1024 or len(parts) > 32:
        raise ValueError("ZIP path exceeds the length or depth limit")
    for part in parts:
        if (len(part) > 255 or part in (".", "..")
                or not PORTABLE.fullmatch(part) or part.endswith((".", " "))
                or DEVICE.fullmatch(part.split(".", 1)[0].rstrip(" "))):
            raise ValueError(f"Non-portable ZIP path: {name!r}")
    return parts


def index_bundle(archive):
    entries = archive.infolist()
    if len(entries) > MAX_ENTRIES or sum(member.file_size for member in entries) > MAX_EXPANDED:
        raise ValueError("ZIP exceeds the entry or expanded-size limit")

    # Include implied directories so case and prefix collisions are rejected
    # before the first write, on case-sensitive and case-insensitive hosts.
    paths = {}
    explicit = set()
    resolved = []
    for member in entries:
        name = member.orig_filename
        is_directory = member.is_dir()
        mode = stat.S_IFMT(member.external_attr >> 16)
        if (member.filename != name or member.flag_bits & 1
                or member.external_attr & 0x400
                or member.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)
                or mode not in (0, stat.S_IFDIR if is_directory else stat.S_IFREG)
                or (is_directory and member.file_size)):
            raise ValueError(f"Unsupported ZIP entry: {name!r}")
        parts = safe_parts(name[:-1] if is_directory else name)
        for index in range(1, len(parts) + 1):
            path = "/".join(parts[:index])
            key = path.casefold()
            current = (path, index < len(parts) or is_directory)
            if paths.setdefault(key, current) != current:
                raise ValueError(f"Case or type collision in ZIP: {path!r}")
        if key in explicit:
            raise ValueError(f"Duplicate ZIP entry: {path!r}")
        explicit.add(key)
        resolved.append((member, parts))

    if paths.get("plan.json") != ("plan.json", False):
        raise ValueError("ZIP must contain plan.json at its root")
    return paths, resolved


def verify_materialized_paths(directory, paths):
    expected = dict(paths.values())
    seen = set()
    pending = [(directory, "")]
    while pending:
        parent, prefix = pending.pop()
        for entry in parent.iterdir():
            name = prefix + entry.name
            info = entry.lstat()
            is_directory = stat.S_ISDIR(info.st_mode)
            reparse = getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            if (name not in expected or expected[name] != is_directory or reparse
                    or not (is_directory or stat.S_ISREG(info.st_mode))):
                raise ValueError(f"Extracted path differs from the ZIP index: {name!r}")
            seen.add(name)
            if is_directory:
                pending.append((entry, name + "/"))
    if seen != expected.keys():
        raise ValueError("Extracted snapshot is missing literal ZIP paths")


def extract_bundle(data, directory):
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        paths, entries = index_bundle(archive)
        for member, parts in entries:
            target = directory.joinpath(*parts)
            if member.is_dir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as output:
                    output.write(archive.read(member))
    verify_materialized_paths(directory, paths)
    return paths


def unique_plan_fields(pairs):
    fields = {}
    for name, value in pairs:
        if name in fields:
            raise ValueError(f"Duplicate plan key: {name!r}")
        fields[name] = value
    return fields


def plan_stage_roots(content):
    if len(content) > MAX_PLAN_BYTES:
        raise ValueError("plan.json exceeds 256 KiB")
    plan = json.loads(content.decode("utf-8"), object_pairs_hook=unique_plan_fields)
    if not isinstance(plan, dict):
        raise ValueError("plan.json must contain an object")
    schema = plan.get("schema_version")
    if schema not in (1, 2) or isinstance(schema, bool):
        raise ValueError("Unsupported rollout plan schema")
    policy = "new-conflicts"
    stages = [(name, plan.get(name)) for name in ("baseline", "candidate")]
    if schema == 2:
        policy = plan.get("policy", policy)
        if policy not in ("new-conflicts", "require-clear"):
            raise ValueError("Policy must be new-conflicts or require-clear")
        checkpoints = plan.get("checkpoints")
        if not isinstance(checkpoints, list) or len(checkpoints) > 8 or "transition" in plan:
            raise ValueError("Schema 2 requires up to eight checkpoints")
        stages.extend((f"checkpoint {index}", stage) for index, stage in enumerate(checkpoints, 1))
    else:
        if "policy" in plan:
            raise ValueError("A rollout policy requires schema 2")
        if "transition" in plan:
            stages.append(("transition", plan["transition"]))
    roots = []
    for name, stage in stages:
        root = stage.get("root") if isinstance(stage, dict) else None
        if not isinstance(root, str):
            raise ValueError(f"{name} requires a ZIP-relative root")
        try:
            relative = root if root == "." else "/".join(safe_parts(root))
        except ValueError as error:
            raise ValueError(f"{name} root must stay inside the ZIP") from error
        roots.append((name, relative))
    return roots, policy


def validate_plan_roots(content, paths):
    roots, policy = plan_stage_roots(content)
    for name, relative in roots:
        if relative != "." and paths.get(relative.casefold()) != (relative, True):
            raise ValueError(f"{name} root is not a directory in the ZIP: {relative!r}")
    return policy


def save_receipt(path, receipt):
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n",
                                         dir=path.parent, delete=False) as file:
            temporary = Path(file.name)
            json.dump(receipt, file, ensure_ascii=True, indent=2)
            file.write("\n")
        temporary.replace(path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def run_gate(bundle, cli):
    receipt = {"schema_version": 1, "bundle_sha256": None, "cli_sha256": None,
               "exit_code": 3, "rollout": None}
    try:
        data = read_bounded(bundle)
        receipt["bundle_sha256"] = sha(data)
        executable = read_bounded(cli)
        receipt["cli_sha256"] = sha(executable)
        with tempfile.TemporaryDirectory(prefix="socket-gate-") as work:
            private = Path(work).resolve(strict=True)
            staging = private / "staging"
            staging.mkdir()
            paths = extract_bundle(data, staging)
            plan = staging / "plan.json"
            policy = validate_plan_roots(plan.read_bytes(), paths)
            local_cli = private / "socket-preflight.cjs"
            local_cli.write_bytes(executable)
            proc = subprocess.run(["node", local_cli, "rollout", "--plan", plan, "--json"],
                                  cwd=private, capture_output=True, timeout=30)
            result = json.loads(proc.stdout)
            code = proc.returncode
            expected = {0: "clear", 1: "regression", 2: "inconclusive", 3: "input_error"}
            if policy == "require-clear":
                expected[1] = "conflict"
            if (not isinstance(result, dict) or code not in expected
                    or result.get("exit_code") != code or result.get("status") != expected[code]
                    or (code == 0 and result.get("complete") is not True)):
                raise ValueError("CLI exit and rollout JSON disagree")
            receipt["rollout"] = result
            receipt["exit_code"] = code
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile, zlib.error,
            EOFError, NotImplementedError, subprocess.SubprocessError) as error:
        receipt["error"] = str(error)
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.report.resolve() in (args.bundle.resolve(), args.cli.resolve()):
            raise ValueError("Report must use a path distinct from the deployment ZIP and CLI")
        receipt = run_gate(args.bundle, args.cli)
        save_receipt(args.report, receipt)
    except (OSError, RuntimeError, ValueError) as error:
        print(f"Cannot write gate receipt: {error}", file=sys.stderr)
        return 3
    if "error" in receipt:
        print(receipt["error"], file=sys.stderr)
    return receipt["exit_code"]


if __name__ == "__main__":
    raise SystemExit(main())
