///|
/// Pinned inputs match the two Debian samples and base-files download.
fn licenses() -> Array[(String, String)] {
  [
    (
      "LGPL-2.1", "20e50fe7aae3e56378ebf0417d9de904f55a0e61e4df315333e632a4d3555d95",
    ),
    (
      "CC0-1.0", "a2010f343487d3f7618affe54f789f5487602331c0a8d03f49e9a7c547cf0499",
    ),
  ]
}

///|
fn license_summary(data : Bytes, digest : String, name : String) -> Json raise {
  expect(
    hash(data) == digest && load_bytes(name) == data,
    "License text mismatch: " + name,
  )
  { "bytes": data.length(), "sha256": digest }
}

///|
fn inspect_sample(bytes : Bytes) -> Json raise {
  let z = @zip.read_all(bytes[:])
  let seen : Map[String, Bool] = Map([])
  for e in z.entries() {
    expect(!seen.contains(e.name()), "Duplicate sample entry_name " + e.name())
    seen[e.name()] = true
  }
  let mut notices = ""
  for
    (name, digest) in [
      (
        "cockpit-ws", "0d80f01f7b3a9f48a9c3d72ad98d376670d31c030156c42c701d241c764954e6",
      ),
      (
        "openssh-server", "af946edbe423f2af7cb2297e68ed177748461b3c8ecee9884ea087bea7b06f92",
      ),
    ] {
    let data = content(z, "notices/" + name + ".txt")
    expect(hash(data) == digest, "Changed notice " + name)
    notices += text(data)
  }
  let provenance = att(
    @json.parse(text(content(z, "provenance.json"))),
    "common_licenses",
  )
  expect(
    obj(provenance).length() == licenses().length(),
    "Unexpected license set",
  )
  let result = Map([])
  for (id, digest) in licenses() {
    let name = "LICENSE-" + id
    let entry_name = "notices/" + name
    let lookup = "/usr/share/common-licenses/" + id
    expect(notices.contains(lookup), "Missing common license reference")
    let lock : Json = {
      "archive_member": entry_name,
      "source_member": "." + lookup,
      "sha256": digest,
      "source_package": {
        "package": "base-files",
        "version": "13.8+deb13u8",
        "architecture": "amd64",
        "url": "https://deb.debian.org/debian/pool/main/b/base-files/base-files_13.8%2Bdeb13u8_amd64.deb",
        "sha256": "f5a0546098f38bad5843380521781fe7214e5a283d3bed63f79c505545f262af",
      },
    }
    expect(att(provenance, id) == lock, "License provenance for " + id)
    result[entry_name] = license_summary(content(z, entry_name), digest, name)
  }
  Json::object(result)
}

///|
fn audit(data : Bytes) -> Json raise {
  let z = @zip.read_all(data[:])
  let documents = Map([])
  let samples = Map([])
  let regressions : Map[String, Json] = Map([])
  for (id, digest) in licenses() {
    let name = "LICENSE-" + id
    documents[name] = license_summary(content(z, name), digest, name)
  }
  for name in ["debian-bad.zip", "debian-fixed.zip"] {
    let path = "samples/" + name
    let bytes = content(z, path)
    expect(
      load_bytes("verification/debian/" + name) == bytes,
      "Different archived sample " + path,
    )
    samples[path] = Json::object({
      "sha256": Json::string(hash(bytes)),
      "licenses": inspect_sample(bytes),
    })
    for (id, _) in licenses() {
      let entry_name = "notices/LICENSE-" + id
      for mutation in ["missing", "truncated", "duplicate"] {
        let key = name + ":" + id + ":" + mutation
        let changed = @zip.read_all(bytes[:])
        let variant = if mutation == "duplicate" {
          duplicate_name(bytes, entry_name)
        } else {
          if mutation == "missing" {
            expect(changed.remove(entry_name[:]), key)
          } else {
            let original = content(changed, entry_name)
            expect(
              changed.replace(entry_name, original[:original.length() - 1]),
              key,
            )
          }
          @zip.write(changed)
        }
        let denied = try {
          ignore(inspect_sample(variant))
          false
        } catch {
          _ => true
        }
        expect(denied, "Accepted " + key)
        regressions[key] = "rejected"
      }
    }
  }
  for name, expected in debian_variants() {
    let path = "samples/" + name
    let bytes = content(z, path)
    expect(bytes == expected, "Unexpected Debian plan variant " + name)
    samples[path] = Json::object({
      "sha256": Json::string(hash(bytes)),
      "licenses": inspect_sample(bytes),
    })
  }
  expect(regressions.length() == 12, "Missing license mutations")
  println("Debian ZIPs and notices match. 12 license mutations rejected.")
  {
    "release_sha256": hash(data),
    "root_licenses": Json::object(documents),
    "samples": Json::object(samples),
    "regressions": Json::object(regressions),
  }
}
