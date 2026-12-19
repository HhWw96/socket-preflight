"""Compare the two released analyzers on in-memory 512-listener fixtures."""
import argparse
import io
import zipfile
import hashlib
import json
import os
import shutil
from extended_cases import stable_version
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def moon_command(override):
    tool = override or shutil.which("moon")
    if not tool:
        raise ValueError("Pass --moon or put MoonBit on PATH")
    return Path(tool).resolve(strict=True)


PROGRAM = r'''
///|
extern "js" fn milliseconds() -> Double = #| () => performance.now()

///|
fn fixture(kind : String) -> Array[@preflight.UnitInput] {
  let units : Array[@preflight.UnitInput] = []
  for i in 0..<64 {
    let name = "bench-\{i}.socket"
    let path = "usr/lib/systemd/system/" + name
    let body = StringBuilder()
    body.write_string("[Socket]\n")
    for j in 1..=8 {
      let addr = if kind == "wildcard" { "[::]" } else if kind == "duplicate" { "127.0.0.1" } else { "127.0.\{i}.\{j}" }
      body.write_string("ListenStream=\{addr}:45391\n")
    }
    units.push({
      name,
      plan: @preflight.select_files([{ fragment: Some(path), drop_ins: [] }]),
      files: [{ path, text: body.to_string() }],
      discovery_issues: [],
    })
  }
  units
}

///|
fn measure(label : String, data : Array[@preflight.UnitInput]) -> Unit {
  let env : @preflight.Environment = { ipv6: "enabled", bindv6only: "0" }
  let mut warmed = 0
  for _ in 0..<25 {
    warmed += @preflight.analyze(data, env).conflict_count
  }
  let start = milliseconds()
  let mut counted = 0
  for _ in 0..<100 {
    counted += @preflight.analyze(data, env).conflict_count
  }
  let elapsed = milliseconds() - start
  println("\{label} \{elapsed} \{counted} \{warmed}")
}

///|
fn main {
  println(@preflight.version)
  for kind in ["distinct", "duplicate", "wildcard"] {
    measure(kind, fixture(kind))
  }
}
'''


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def execute(*args, cwd=ROOT, env=None):
    return subprocess.check_output(args, cwd=cwd, env=env, encoding="utf-8", timeout=100).strip()


def setup(root, version, moon):
    library = root / "preflight"
    driver = root / "bench"
    library.mkdir(parents=True)
    driver.mkdir()
    tag = f"v{version}"
    with zipfile.ZipFile(io.BytesIO(git("archive", "--format=zip", tag))) as archive:
        for name in archive.namelist():
            if name.startswith(("bundle/", "internal/deployment/")) and (
                    name.endswith("/moon.pkg") or (name.endswith(".mbt") and not name.endswith("test.mbt"))):
                (library / name).parent.mkdir(exist_ok=True, parents=True)
                (library / name).write_bytes(archive.read(name))
            if "/" not in name and (name in {"moon.mod", "moon.pkg", "README.md"} or
                                    (name.endswith(".mbt") and not name.endswith("_wbtest.mbt"))):
                (library / name).write_bytes(archive.read(name))
    (root / "moon.work").write_text('members = ["preflight", "bench"]\n', encoding="utf-8")
    (driver / "moon.mod").write_text(
        f'name = "example/core-bench"\nimport {{ "HhWw96/socket-preflight@{version}", }}\n'
        'preferred_target = "js"\n', encoding="utf-8")
    (driver / "moon.pkg").write_text(
        'import { "HhWw96/socket-preflight" @preflight, }\npkgtype(kind: "executable")\n', encoding="utf-8")
    (driver / "main.mbt").write_text(PROGRAM.strip() + "\n", encoding="utf-8")
    env = os.environ.copy()
    env.pop("MOON_WORK", None)
    if (moon.parents[1] / "lib/core/moon.mod").exists():
        env["MOON_HOME"] = str(moon.parents[1])
    execute(moon, "build", "--target", "js", "--release", "--frozen",
            "--deny-warn", ".", cwd=driver, env=env)
    artifact, = [path for path in root.rglob("core-bench.js") if path.is_file()]
    cli = artifact.with_suffix(".cjs")
    cli.write_bytes(artifact.read_bytes())
    return cli


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline")
    parser.add_argument("candidate")
    parser.add_argument("--moon")
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    names = (args.baseline, args.candidate)
    if stable_version(names[0]) >= stable_version(names[1]):
        parser.error("Use two increasing versions without a v prefix, from a trusted local checkout")
    moon = moon_command(args.moon)
    samples = {name: {"distinct": [], "duplicate": [], "wildcard": []} for name in names}
    checksums = {"distinct": 0, "duplicate": 130_816, "wildcard": 130_816}
    with tempfile.TemporaryDirectory(prefix="perf-") as work:
        root = Path(work)
        bins = {name: setup(root / name, name, moon) for name in names}
        for trial in range(9):
            order = names if trial % 2 == 0 else reversed(names)
            for name in order:
                rows = execute("node", bins[name]).splitlines()
                assert rows[0] == name and len(rows) == 4, rows
                for line in rows[1:]:
                    label, elapsed, proof, warmup = line.split()
                    assert int(proof) == checksums[label] * 100 and int(warmup) == checksums[label] * 25
                    samples[name][label].append(float(elapsed) / 100)
    output = {
        "host": platform.platform(), "node": execute("node", "--version"),
        "moon": execute(moon, "version").split(")")[0]+")",
        "method": "Node monotonic timer around analyze only: in-memory input, 25 warm-ups, 100 calls per trial, alternating versions",
        "commits": {name: git("rev-parse", f"v{name}^{{commit}}").decode().strip() for name in names},
        "rounds": 9, "listening_endpoints": 512, "ports": 1, "expected_conflicts": checksums,
        "driver_sha256": hashlib.sha256(PROGRAM.encode()).hexdigest(),
        "results": {},
    }
    for workload in checksums:
        old, new = [samples[name][workload] for name in names]
        before, after = statistics.median(old), statistics.median(new)
        output["results"][workload] = {names[0]: old, names[1]: new, "baseline_median_ms": before,
                                       "candidate_median_ms": after, "percent_change": (after / before - 1) * 100}
        print(f"{workload}: {before:.3f} ms -> {after:.3f} ms per analysis", flush=True)
    args.report.write_text(json.dumps(output, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
