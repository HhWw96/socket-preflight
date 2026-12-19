"""Follow one SSH test socket from temporary coexistence through recreation."""

import json
from pathlib import Path
import re

from build_debian_example import OVERRIDE, override, sha
from verify_debian_systemd import LOCKED_UNITS, STUB, add_issue_stub
from verify_extended_systemd import probe_bind
from verify_systemd import RUNTIME, VENDOR, SandboxUnits, properties, run


def fixture(root):
    """Read only hash-pinned units and both exact port overrides."""
    files = {}
    for unit in ("cockpit.socket", "ssh.socket"):
        path = VENDOR + unit
        data = (root / "overlap" / path).read_bytes()
        if sha(data) != LOCKED_UNITS[unit]:
            raise ValueError("Unexpected Debian unit")
        files[path] = data.decode("utf-8")
    if (sha((root / "after" / VENDOR / "ssh.socket").read_bytes()) != LOCKED_UNITS["ssh.socket"]
            or (root / "overlap" / OVERRIDE).read_bytes() != override(19091)
            or (root / "after" / OVERRIDE).read_bytes() != override(9090)):
        raise ValueError("Unexpected Debian cutover fixture")
    return files


def observe(ns, ssh, label):
    props = properties(ssh)
    if props["NetworkNamespacePath"] != ns or props["SubState"] != "listening":
        raise RuntimeError("Unexpected SSH lab socket state")
    rows = run("nsenter", "--net=" + ns, "ss", "-Hlnte").stdout.splitlines()
    sockets = {}
    for row in rows:
        endpoint = row.split()[3]
        port = endpoint.rsplit(":", 1)[-1]
        if port in ("9090", "19091"):
            inode = re.search(r"\bino:([1-9][0-9]*)\b", row)
            assert inode and port not in sockets, row
            sockets[port] = {"endpoint": endpoint, "inode": inode[1]}
    errno = {p: probe_bind(ns, "127.0.0.1:" + p, "both") for p in ("9090", "19091")}
    for p, result in errno.items():
        assert result == ("EADDRINUSE" if p in sockets else "bound"), (label, result, sockets)
    return {"phase": label, "configured": props["Listen"], "listening": sockets, "bind": errno}


def continuous_trial(files):
    sandbox = SandboxUnits()
    try:
        anchor, ns = sandbox.start_private_network()
        add_issue_stub(sandbox)
        if run("nsenter", "--net=" + ns, "cat", "/proc/sys/net/ipv6/bindv6only").stdout.strip() != "0":
            raise ValueError("Expected dual-stack defaults in the private network")
        for path, content in files.items():
            sandbox.write(path, content)
        sandbox.write(OVERRIDE, override(19091).decode("ascii"))
        for unit in ("cockpit", "ssh"):
            sandbox.write(RUNTIME + unit + ".service", STUB)
            sandbox.write(RUNTIME + unit + ".socket.d/00-isolate.conf",
                          f"[Unit]\nDefaultDependencies=no\nRequires={anchor}\nAfter={anchor}\n"
                          f"[Socket]\nNetworkNamespacePath={ns}\nExecStartPost=\nExecStopPost=\n")
        cockpit, ssh = sandbox.name("cockpit.socket"), sandbox.name("ssh.socket")
        run("systemctl", "daemon-reload")
        for unit in (cockpit, ssh):
            info = properties(unit)
            if (info["NetworkNamespacePath"] != ns
                    or Path(info["FragmentPath"]).resolve() != (Path("/") / VENDOR / unit).resolve()
                    or run("systemctl", "show", unit, "-p", "ExecStartPost,ExecStopPost", "--value").stdout.strip()):
                raise RuntimeError("Unexpected experiment unit, hook or namespace")
        run("systemctl", "start", cockpit, ssh)
        shared = observe(ns, ssh, "coexist")
        assert set(shared["listening"]) == {"9090", "19091"}
        assert shared["listening"]["19091"]["endpoint"] == "127.0.0.1:19091"
        run("systemctl", "stop", cockpit)
        alone = observe(ns, ssh, "after-cockpit")
        assert alone["listening"] == {"19091": shared["listening"]["19091"]}
        # Append a later override. Do not edit any pre-existing file.
        sandbox.write(OVERRIDE.replace("20-move-port", "90-cutover"), override(9090).decode("ascii"))
        run("systemctl", "daemon-reload")
        reload_only = observe(ns, ssh, "reload-only")
        assert reload_only["configured"] == ["127.0.0.1:9090 (Stream)"], reload_only
        run("systemctl", "stop", ssh)
        for p in ("9090", "19091"):
            assert probe_bind(ns, "127.0.0.1:" + p, "both") == "bound"
        run("systemctl", "start", ssh)
        rebuilt = observe(ns, ssh, "recreated")
        assert set(rebuilt["listening"]) == {"9090"}
        assert rebuilt["listening"]["9090"]["endpoint"] == "127.0.0.1:9090"
        assert rebuilt["bind"]["19091"] == "bound"
        return {"steps": [shared, alone, reload_only, rebuilt], "pass": True}
    finally:
        sandbox.cleanup()
        if any(path.exists() for path in sandbox.files + sandbox.dirs):
            raise RuntimeError("Experiment files remained after cleanup")


def verify_cutover(cli, work, repetitions):
    fixed = work / "fixed"
    files = fixture(fixed)
    plan = json.loads((fixed / "plan.json").read_bytes())
    plan["schema_version"] = 2
    plan["checkpoints"] = [dict(plan.pop("transition"), name="transition")]
    proposed = fixed / "cutover.json"
    outcomes = []
    for confirmed, expected in [(False, 2), (True, 0)]:
        if confirmed:
            plan["candidate"]["rebind_units"] = ["ssh.socket"]
        proposed.write_text(json.dumps(plan), encoding="utf-8")
        proc = run("node", cli, "repair", "--original", work / "bad/plan.json",
                   "--proposed", proposed, "--unit", "ssh.socket", "--json", check=False)
        result = json.loads(proc.stdout)
        assert proc.returncode == result["exit_code"] == expected, result
        outcomes.append({"declared": confirmed, "result": result["status"], "code": expected})
    return {"continuous_cutover": "debian-ssh", "predictions": outcomes,
            "trials": [continuous_trial(files) for _ in range(repetitions)], "pass": True}
