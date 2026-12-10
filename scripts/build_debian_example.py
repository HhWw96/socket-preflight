#!/usr/bin/env python3
"""Assemble two deployment ZIPs from the original Debian socket unit files."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import tarfile
from urllib.request import urlopen
import zipfile


VENDOR = "usr/lib/systemd/system/"
OVERRIDE = "etc/systemd/system/ssh.socket.d/20-move-port.conf"
ROOT = Path(__file__).resolve().parents[1]
COMMON_LICENSES = {
    "LGPL-2.1": "20e50fe7aae3e56378ebf0417d9de904f55a0e61e4df315333e632a4d3555d95",
    "CC0-1.0": "a2010f343487d3f7618affe54f789f5487602331c0a8d03f49e9a7c547cf0499",
}
LICENSE_SOURCE = {
    "package": "base-files",
    "version": "13.8+deb13u8",
    "architecture": "amd64",
    "url": "https://deb.debian.org/debian/pool/main/b/base-files/base-files_13.8%2Bdeb13u8_amd64.deb",
    "sha256": "f5a0546098f38bad5843380521781fe7214e5a283d3bed63f79c505545f262af",
}
PACKAGES = {
    "cockpit-ws": {
        "version": "337-1+deb13u2",
        "pool": "c/cockpit/cockpit-ws_337-1+deb13u2_amd64.deb",
        "size": 1038576,
        "sha256": "f74347e89be9f25da9645f2975cb9d8227333c2461782bd701b6cf9fcc43ff1c",
        "unit": "cockpit.socket",
        "unit_sha256": "96adc7b29940859acac3ec3464720917b86392a28ff5a200d1f89a9f40aa21f5",
        "copyright_sha256": "0d80f01f7b3a9f48a9c3d72ad98d376670d31c030156c42c701d241c764954e6",
    },
    "openssh-server": {
        "version": "1:10.0p1-7+deb13u4",
        "pool": "o/openssh/openssh-server_10.0p1-7+deb13u4_amd64.deb",
        "size": 602372,
        "sha256": "b4a02524fd2be375624d917ee8102a16567e9e8dd786b41c35e22360cdd37f9d",
        "unit": "ssh.socket",
        "unit_sha256": "9c36778605edb201ec5b7d1676887fc00249fa1b2582ec89e158c55b45b4659c",
        "copyright_url": "https://metadata.ftp-master.debian.org/changelogs/main/o/openssh/openssh_10.0p1-7+deb13u4_copyright",
        "copyright_sha256": "af946edbe423f2af7cb2297e68ed177748461b3c8ecee9884ea087bea7b06f92",
    },
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def load_common_licenses(root=ROOT):
    texts = {}
    for name, digest in COMMON_LICENSES.items():
        path = root / f"LICENSE-{name}"
        content = path.read_bytes()
        if sha(content) != digest:
            raise ValueError(f"Full license text does not match the Debian lock: {path}")
        texts[name] = content
    return texts


def license_provenance():
    return {
        name: {
            "archive_member": f"notices/LICENSE-{name}",
            "source_member": f"./usr/share/common-licenses/{name}",
            "sha256": digest,
            "source_package": LICENSE_SOURCE,
        }
        for name, digest in COMMON_LICENSES.items()
    }


def verify_sample_licenses(data, texts):
    """Require the original notices and every referenced common-license text."""
    with zipfile.ZipFile(io.BytesIO(data)) as bundle:
        names = bundle.namelist()
        if len(names) != len(set(names)):
            raise ValueError("Duplicate sample ZIP members")

        def read(name):
            if name not in names:
                raise ValueError(f"Missing license or provenance member: {name}")
            return bundle.read(name)

        references = set()
        for package, spec in PACKAGES.items():
            member = f"notices/{package}.txt"
            notice = read(member)
            if sha(notice) != spec["copyright_sha256"]:
                raise ValueError(f"Copyright notice does not match the Debian lock: {member}")
            references.update(match.decode("ascii") for match in
                              re.findall(rb"/usr/share/common-licenses/([A-Za-z0-9.-]+)", notice))
        if references != set(COMMON_LICENSES):
            raise ValueError(f"Unexpected common-license references: {sorted(references)}")
        result = {}
        for name, expected in license_provenance().items():
            member = expected["archive_member"]
            content = read(member)
            if content != texts[name] or sha(content) != expected["sha256"]:
                raise ValueError(f"Full license text does not match the Debian lock: {member}")
            result[member] = {"sha256": sha(content), "bytes": len(content)}
        provenance = json.loads(read("provenance.json"))
        if not isinstance(provenance, dict) or provenance.get("common_licenses") != license_provenance():
            raise ValueError("Common-license provenance does not match the Debian lock")
        return result


def data_tar(package):
    # Only called on the two verified Debian archives.
    if not package.startswith(b"!<arch>\n"):
        raise ValueError("Not a Debian ar archive")
    pos = 8
    while pos + 60 <= len(package):
        header = package[pos:pos + 60]
        length = int(header[48:58])
        start = pos + 60
        if header[58:] != b"`\n" or not 0 <= length <= len(package) - start:
            raise ValueError("Invalid Debian member bounds")
        if header[:16].rstrip(b" /").startswith(b"data.tar"):
            return tarfile.open(fileobj=io.BytesIO(package[start:start + length]), mode="r:*")
        pos = start + length + length % 2
    raise ValueError("Debian archive has no data tar")


def read_package(name, spec, local):
    url = "https://deb.debian.org/debian/pool/main/" + spec["pool"]
    file = Path(spec["pool"]).name
    if local is None:
        with urlopen(url, timeout=30) as source:
            package = source.read(spec["size"] + 1)
    else:
        with (local / file).open("rb") as source:
            package = source.read(spec["size"] + 1)
    if len(package) != spec["size"] or sha(package) != spec["sha256"]:
        raise ValueError(f"Package does not match the locked SHA-256: {file}")
    with data_tar(package) as archive:
        with archive.extractfile("./" + VENDOR + spec["unit"]) as source:
            unit = source.read()
        if "copyright_url" not in spec:
            with archive.extractfile(f"./usr/share/doc/{name}/copyright") as source:
                notice = source.read()
        else:
            # Debian links this package's docs to openssh-client.
            notice_url = spec["copyright_url"]
            if local is None:
                with urlopen(notice_url, timeout=30) as source:
                    notice = source.read(65537)
            else:
                with (local / notice_url.rsplit("/", 1)[1]).open("rb") as source:
                    notice = source.read(65537)
    if sha(notice) != spec["copyright_sha256"]:
        raise ValueError(f"Copyright file does not match the lock: {name}")
    if sha(unit) != spec["unit_sha256"]:
        raise ValueError(f"Unit bytes differ from the lock: {name}")
    metadata = {**spec, "url": url, "architecture": "amd64", "copyright_sha256": sha(notice)}
    return unit, notice, metadata


def override(port):
    return f"[Socket]\nListenStream=\nListenStream=127.0.0.1:{port}\n".encode("ascii")


def write_bundle(path, entries):
    temporary = path.with_suffix(".zip.tmp")
    try:
        with zipfile.ZipFile(temporary, "w") as bundle:
            for name, content in sorted(entries.items()):
                member = zipfile.ZipInfo(name)
                member.create_system = 3
                member.external_attr = 0o100644 << 16
                # Stored members give byte-for-byte results across zlib versions.
                bundle.writestr(member, content)
        temporary.replace(path)
    finally:
        temporary.unlink(missing_ok=True)
    return sha(path.read_bytes())


def build(output, local):
    texts = load_common_licenses()
    cockpit, cockpit_notice, cockpit_source = read_package("cockpit-ws", PACKAGES["cockpit-ws"], local)
    ssh, ssh_notice, ssh_source = read_package("openssh-server", PACKAGES["openssh-server"], local)
    plan = {
        "schema_version": 1,
        "environment": {"ipv6": "enabled", "bindv6only": "0"},
        "baseline": {"root": "before", "units": ["cockpit.socket"]},
        "transition": {"root": "overlap", "units": ["cockpit.socket", "ssh.socket"]},
        "candidate": {"root": "after", "units": ["ssh.socket"]},
    }
    sources = {"cockpit-ws": cockpit_source, "openssh-server": ssh_source}
    common = {
        "plan.json": (json.dumps(plan, indent=2) + "\n").encode(),
        "before/" + VENDOR + "cockpit.socket": cockpit,
        "overlap/" + VENDOR + "cockpit.socket": cockpit,
        "overlap/" + VENDOR + "ssh.socket": ssh,
        "after/" + VENDOR + "ssh.socket": ssh,
        "after/" + OVERRIDE: override(9090),
        "notices/cockpit-ws.txt": cockpit_notice,
        "notices/openssh-server.txt": ssh_notice,
        "provenance.json": (json.dumps({"packages": sources, "experiment_overlay": OVERRIDE,
                                        "common_licenses": license_provenance()}, indent=2) + "\n").encode(),
    }
    common.update({f"notices/LICENSE-{name}": content for name, content in texts.items()})
    output.mkdir(parents=True, exist_ok=True)
    results = {}
    for name, port in (("debian-bad.zip", 9090), ("debian-fixed.zip", 19091)):
        path = output / name
        results[name] = write_bundle(path, {**common, "overlap/" + OVERRIDE: override(port)})
        verify_sample_licenses(path.read_bytes(), texts)
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--packages-dir", type=Path, help="Use local copies of the locked .deb files and OpenSSH notice")
    args = parser.parse_args()
    try:
        for name, digest in build(args.out, args.packages_dir).items():
            print(f"{digest}  {name}")
    except (OSError, ValueError, KeyError, tarfile.TarError) as error:
        parser.exit(3, f"{error}\n")


if __name__ == "__main__":
    main()
