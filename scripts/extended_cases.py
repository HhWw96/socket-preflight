"""Shared inputs for the extended archive and Linux manager checks."""

from dataclasses import dataclass


ADMIN = "etc/systemd/system/"
RUNTIME = "run/systemd/system/"
VENDOR = "usr/lib/systemd/system/"
PORT = 45391
PAIR = ("admin.socket", "public.socket")


@dataclass(frozen=True)
class Case:
    name: str
    suite: str
    units: tuple[str, str]
    files: dict[str, str]
    endpoints: tuple[tuple[str, ...], tuple[str, ...]]
    selected: tuple[tuple[str, ...], tuple[str, ...]]
    outcome: str
    conflict: str | None = None


def listener(endpoint, mode=None, reset=False, port=PORT):
    text = "[Socket]\n"
    if mode:
        text += f"BindIPv6Only={mode}\n"
    if reset:
        text += "ListenStream=\n"
    return text + f"ListenStream={endpoint}:{port}\n"


def cases():
    long_name = "edge-zone-public.socket"
    prefix_name = "edge-zone-.socket.d/20-socket-preflight.conf"
    wide_file = ADMIN + "socket.d/40-socket-preflight.conf"
    specific_file = VENDOR + long_name + ".d/40-socket-preflight.conf"
    shared = {
        VENDOR + "admin.socket": listener("127.0.0.1"),
        VENDOR + long_name: listener("[::]", "both"),
        ADMIN + prefix_name: listener("[::]", "both", reset=True, port=45392),
        ADMIN + "edge-.socket.d/20-socket-preflight.conf": listener("[::]", "both", reset=True),
        VENDOR + long_name + ".d/20-socket-preflight.conf": listener("[::]", "both", reset=True),
        wide_file: "[Socket]\nBacklog=32\n",
        specific_file: "[Socket]\nBacklog=64\n",
    }
    yield Case("prefix-and-type-wide-precedence", "drop-ins", ("admin.socket", long_name), shared,
               (("127.0.0.1:45391",), ("[::]:45392",)), ((wide_file,), (ADMIN + prefix_name, specific_file)),
               "coexist")

    names = ("admin.socket", "public.socket")
    mapped = "[::ffff:127.0.0.1]"
    for name, left, right, left_mode, right_mode, outcome, conflict in (
        ("mapped-v4-overlap", mapped, "127.0.0.1", "both", None, "conflict", "ipv4_mapped_overlap"),
        ("mapped-v4-wildcard", mapped, "0.0.0.0", "both", None, "conflict", "ipv4_mapped_overlap"),
        ("mapped-disjoint-v4", mapped, "127.0.0.2", "both", None, "coexist", None),
        ("mapped-ipv6-only-wildcard", mapped, "[::]", "both", "ipv6-only", "coexist", None),
        ("mapped-dual-stack-wildcard", mapped, "[::]", "both", "both", "conflict", "dual_stack_overlap"),
        ("mapped-hex-equivalence", "[0:0:0:0:0:FFFF:7F00:1]", mapped, "both", "both", "conflict", "same_address"),
        ("mapped-explicit-ipv6-only-fails", mapped, "127.0.0.1", "ipv6-only", None, "invalid_bind", None),
    ):
        data = {VENDOR + name: listener(endpoint, mode)
                for name, endpoint, mode in zip(names, (left, right), (left_mode, right_mode), strict=True)}
        yield Case(name, "mapped", names, data, ((f"{mapped}:{PORT}",), (f"{right}:{PORT}",)),
                   ((), ()), outcome, conflict)


def case_path_cases():
    bind = listener("127.0.0.1")
    relocate = listener("127.0.0.1", reset=True, port=45392)
    base = {VENDOR + unit: bind for unit in PAIR}
    overlap = (("127.0.0.1:45391",), ("127.0.0.1:45391",))
    for name, extra in (
        ("fragment-case", ADMIN + "Public.socket"),
        ("drop-in-directory-case", ADMIN + "Public.socket.d/20-site.conf"),
        ("drop-in-suffix-case", ADMIN + "public.socket.d/20-site.CONF"),
    ):
        yield Case(name, "filename-case", PAIR, {**base, extra: relocate},
                   overlap, ((), ()), "conflict", "same_address")
    long_unit = "edge-zone-public.socket"
    inherited = {VENDOR + "admin.socket": bind, VENDOR + long_unit: bind,
                 ADMIN + "Edge-zone-.socket.d/20-site.conf": relocate}
    yield Case("inherited-prefix-case", "filename-case", ("admin.socket", long_unit),
               inherited, overlap, ((), ()), "conflict", "same_address")

    upper = ADMIN + "public.socket.d/20-Site.conf"
    lower = VENDOR + "public.socket.d/20-site.conf"
    yield Case("drop-in-basename-order", "filename-case", PAIR,
               {**base, upper: relocate, lower: listener("127.0.0.1", reset=True)},
               overlap, ((), (upper, lower)), "conflict", "same_address")
    exact_units = ("admin.socket", "Public.socket")
    exact = {VENDOR + unit: bind for unit in exact_units}
    selected = ADMIN + "Public.socket.d/20-Site.conf"
    yield Case("exact-uppercase-unit-and-drop-in", "filename-case", exact_units,
               {**exact, selected: relocate}, (("127.0.0.1:45391",), ("127.0.0.1:45392",)),
               ((), (selected,)), "coexist")

def reset_matrix():
    """Paired positive/negative controls for a single cross-type reset."""
    for key in ("ListenStream", "ListenDatagram"):
        for conflict in (False, True):
            label = f"reset-{key}-{'conflict' if conflict else 'clear'}"
            peer, old = "127.0.0.1:45401", "127.0.0.2:45401"
            incoming = "0.0.0.0:45401" if conflict else old
            original = old if conflict else "0.0.0.0:45401"
            files = {
                VENDOR + "peer.socket": f"[Socket]\nListenStream={peer}\n",
                VENDOR + "move.socket": f"[Socket]\nListenStream={original}\n",
                ADMIN + "move.socket.d/20-migrate.conf":
                    f"[Socket]\n{key}=\nListenStream={incoming}\n",
            }
            yield label, files, {"peer.socket": [peer], "move.socket": [incoming]}, int(conflict), key

def put(root, relative, data):
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    if isinstance(data, bytes):
        path.write_bytes(data)
    else:
        path.write_text(data, encoding="utf-8")

# Versions are needed only for experiments against historical releases.
from pathlib import Path
import re


VERSION_PATTERN = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"


def stable_version(version):
    if not re.fullmatch(VERSION_PATTERN, version):
        raise ValueError(f"Invalid stable package version: {version!r}")
    return tuple(map(int, version.split(".")))


def package_version(path):
    stem = Path(path).stem
    if not stem.startswith("socket-preflight-v"):
        raise ValueError(f"Invalid release filename: {path}")
    return stable_version(stem.removeprefix("socket-preflight-v"))
