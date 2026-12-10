#!/usr/bin/env python3
"""Audit the Debian license texts in the source and in a distributed release ZIP."""

import argparse
import io
import json
from pathlib import Path
import warnings
import zipfile

from build import DEBIAN_SAMPLES, ROOT
from build_debian_example import COMMON_LICENSES, load_common_licenses, sha, verify_sample_licenses


def without_or_truncated(data, member, *, truncate=False, duplicate=False):
    stream = io.BytesIO()
    with zipfile.ZipFile(io.BytesIO(data)) as original, zipfile.ZipFile(stream, "w") as changed:
        for info in original.infolist():
            content = original.read(info)
            if info.filename == member:
                if truncate:
                    changed.writestr(info, content[:128])
                elif duplicate:
                    with warnings.catch_warnings():
                        warnings.simplefilter("ignore", UserWarning)
                        changed.writestr(info, content)
                        changed.writestr(info, content)
            else:
                changed.writestr(info, content)
    return stream.getvalue()


def verify(release):
    texts = load_common_licenses()
    result = {
        "release_sha256": sha(release.read_bytes()),
        "root_licenses": {},
        "samples": {},
        "regressions": {},
    }
    with zipfile.ZipFile(release) as bundle:
        names = bundle.namelist()
        if len(names) != len(set(names)) or bundle.testzip() is not None:
            raise ValueError("Duplicate or corrupt release ZIP members")
        for name in COMMON_LICENSES:
            member = f"LICENSE-{name}"
            if member not in names or bundle.read(member) != texts[name]:
                raise ValueError(f"Missing or nonmatching full license text in release ZIP: {member}")
            result["root_licenses"][member] = {"sha256": sha(texts[name]), "bytes": len(texts[name])}
        for name in DEBIAN_SAMPLES:
            member = f"samples/{name}"
            source = (ROOT / "verification/debian" / name).read_bytes()
            source_licenses = verify_sample_licenses(source, texts)
            if member not in names:
                raise ValueError(f"Missing sample in release ZIP: {member}")
            data = bundle.read(member)
            licenses = verify_sample_licenses(data, texts)
            if source != data or source_licenses != licenses:
                raise ValueError(f"Packaged sample differs from the verified source ZIP: {member}")
            result["samples"][member] = {"sha256": sha(data), "licenses": licenses}
            for license_id in COMMON_LICENSES:
                license_member = f"notices/LICENSE-{license_id}"
                for label, flags in (("missing", {}), ("truncated", {"truncate": True}),
                                     ("duplicate", {"duplicate": True})):
                    variant = without_or_truncated(data, license_member, **flags)
                    try:
                        verify_sample_licenses(variant, texts)
                    except ValueError:
                        result["regressions"][f"{name}:{license_id}:{label}"] = "rejected"
                    else:
                        raise ValueError(f"Accepted sample with {label} license: {member}/{license_member}")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    try:
        result = verify(args.release)
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(3, f"License verification failed: {error}\n")
    if args.report:
        args.report.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"Verified full texts in release and both Debian ZIPs; {len(result['regressions'])} negative checks passed.")


if __name__ == "__main__":
    main()
