///|
/// Extract trusted, versioned samples for round-trip tests only. User-provided
/// deployment ZIPs always stay in the in-memory reader.
fn unpack_fixture(data : Bytes, dir : String) -> Unit raise {
  for e in @zip.read_all(data[:]).entries() {
    let name = e.name()
    let folder = name.has_suffix("/")
    let rel = if folder { name[:name.length() - 1].to_owned() } else { name }
    expect(@deployment.safe_path(rel), name)
    if folder {
      make_dir(dir + "/" + rel)
    } else {
      write_bytes(dir + "/" + rel, e.data().to_owned())
    }
  }
}

///|
fn sample(r : Release, name : String) -> String {
  r.root + "/samples/debian-" + name + ".zip"
}

///|
fn content(z : @zip.Archive, name : String) -> Bytes raise {
  guard z.get(name[:]) is Some(data) else { fail("Missing " + name) }
  data.to_owned()
}

///|
fn deployment_zip(
  base : Bytes,
  plan : Json,
  extra~ : String = "",
) -> Bytes raise {
  let z = @zip.read_all(base[:])
  let body = encode(plan.stringify())
  expect(z.replace("plan.json", body[:]), "Missing plan.json")
  if extra == "targets" {
    @deployment.store_entry(
      z, "target/usr/lib/systemd/system/v4.socket", b"[Socket]\nListenStream=127.0.0.1:45397\n",
    )
    @deployment.store_entry(
      z, "target/usr/lib/systemd/system/v6.socket", b"[Socket]\nListenStream=[::]:45397\n",
    )
  } else if extra != "" {
    if extra == "before/Snapshot" {
      @deployment.store_entry(z, "before/snapshot", b"second")
    }
    @deployment.store_entry(z, extra, b"first")
  }
  @zip.write(z)
}

///|
/// Mutate only the ZIP metadata under test, leaving the payload checksums intact.
fn duplicate_name(data : Bytes, name : String) -> Bytes raise {
  let copy = "x" + name[1:].to_owned()
  let z = @zip.read_all(data[:])
  @deployment.store_entry(z, copy, b"duplicate")
  let raw = @zip.write(z)
  let needle = encode(copy)
  guard raw.find(needle[:]) is Some(a) && raw[a + 1:].find(needle[:]) is Some(b) else {
    fail("ZIP name not present twice")
  }
  let first = encode(name)[0]
  Bytes::makei(raw.length(), i => {
    if i == a || i == a + 1 + b {
      first
    } else {
      raw[i]
    }
  })
}

///|
fn change_kind(data : Bytes) -> Bytes raise {
  guard data.find(b"PK\x01\x02") is Some(header) else {
    fail("No central directory")
  }
  // Unix symlink mode (S_IFLNK) in the high word of the external attributes.
  Bytes::makei(data.length(), i => {
    if i == header + 5 {
      b'\x03'
    } else if i == header + 41 {
      b'\xa1'
    } else {
      data[i]
    }
  })
}

///|
fn check_gate(
  r : Release,
  checks : Map[String, Json],
  id : String,
  zip : Bytes,
  code : Int32,
) -> Json raise {
  let path = r.root + "/" + id
  write_bytes(path + ".zip", zip)
  ignore(
    r.command(
      ["gate", "--bundle", path + ".zip", "--report", path + ".json"],
      code,
    ),
  )
  let record = read_json(path + ".json")
  expect(
    key(record, "bundle_sha256") == hash(zip) &&
    key(record, "cli_sha256") == hash(load_bytes(r.entry)) &&
    att(record, "exit_code") == @json.to_json(code),
    id + " receipt identity",
  )
  match @bundle.read(zip) {
    Ok(value) =>
      expect(
        value.exit_code == code && att(record, "rollout") == value.report,
        id + " library result",
      )
    Err(_) =>
      expect(
        code == 3 && att(record, "rollout") == @json.null,
        id + " invalid ZIP",
      )
  }
  checks[id] = record
  att(record, "rollout")
}

///|
fn variants(
  r : Release,
  checks : Map[String, Json],
  data : Bytes,
) -> Unit raise {
  let original = @json.parse(text(content(@zip.read_all(data[:]), "plan.json")))
  let base = att(original, "baseline")
  let last = att(original, "candidate")
  let environment = att(original, "environment")
  let during = att(original, "transition")
  let point : Json = {
    "name": "during",
    "root": att(during, "root"),
    "units": att(during, "units"),
  }
  let multi : Json = {
    "schema_version": 2,
    "baseline": base,
    "candidate": last,
    "checkpoints": [point],
    "environment": environment,
  }
  let probe = fn(name : String, plan : Json, code : Int32) -> Json raise {
    check_gate(r, checks, name, deployment_zip(data, plan), code)
  }
  let stages = probe("named-checkpoint-deployment-bundle", multi, 1)
  let checkpoint = att(items(att(stages, "checkpoints"))[0], "result")
  expect(
    att(items(att(checkpoint, "new_conflicts"))[0], "port") == 9090,
    "named checkpoint",
  )
  obj(multi)["baseline"] = during
  ignore(probe("default-policy-allows-existing-conflict", multi, 0))
  obj(multi)["policy"] = "require-clear"
  let strict = probe("strict-policy-blocks-existing-conflict", multi, 1)
  let comparison = att(items(att(strict, "checkpoints"))[0], "result")
  expect(
    att(strict, "status") == "conflict" &&
    !items(att(comparison, "existing_conflicts")).is_empty() &&
    items(att(comparison, "new_conflicts")).is_empty(),
    "Existing conflict",
  )
  obj(multi)["baseline"] = base
  obj(multi).remove("policy")
  obj(point)["root"] = "../outside"
  ignore(probe("checkpoint-root-stays-inside-bundle", multi, 3))
  obj(point)["root"] = att(during, "root")
  obj(last)["environment"] = { "ipv6": "enabled", "bindv6only": "1" }
  let mixed = probe(
    "receipt-retains-conflict-with-unverified-candidate", multi, 1,
  )
  expect(
    att(mixed, "complete") == false &&
    att(items(att(mixed, "issues"))[0], "code") == "unverified_rebind",
    "mixed",
  )
  obj(last).remove("environment")
  let v4 : Json = { "ipv6": "enabled", "bindv6only": "0" }
  let units : Json = ["v4.socket", "v6.socket"]
  let candidate : Json = { "root": "target", "environment": v4, "units": units }
  let scope : Json = {
    "schema_version": 2,
    "environment": { "ipv6": "enabled", "bindv6only": "1" },
    "baseline": { "root": "target", "units": units },
    "checkpoints": [],
    "candidate": candidate,
    "policy": "require-clear",
  }
  let gap = check_gate(
    r,
    checks,
    "stage-rebind-unverified-blocks",
    deployment_zip(data, scope, extra="targets"),
    2,
  )
  expect(
    att(items(att(gap, "issues"))[0], "code") == "unverified_rebind",
    "gap",
  )
  obj(candidate)["rebind_all"] = true
  let conflict = check_gate(
    r,
    checks,
    "stage-rebind-confirmed-detects-conflict",
    deployment_zip(data, scope, extra="targets"),
    1,
  )
  expect(
    att(items(att(att(conflict, "candidate"), "new_conflicts"))[0], "port") ==
    45397,
    "target",
  )
  obj(original)["environment"] = { "ipv6": "enabled", "bindv6only": "unknown" }
  ignore(probe("unmodelled_environment", original, 2))
  obj(original)["environment"] = environment
  for
    (id, root) in [
      ("absolute_plan_root", "C:/outside"),
      ("parent_plan_root", "../outside"),
      ("case-mismatched-stage-root", "AFTER"),
    ] {
    obj(last)["root"] = Json::string(root)
    ignore(probe(id, original, 3))
  }
  obj(last)["root"] = "after"
  for
    (id, extra) in [
      ("escape_member", "../escaped"),
      ("case_fold_directory", "Before/test.txt"),
      ("materialized-literal-paths", "before/Snapshot"),
      ("type_collision", "before"),
      ("device_name", "notes/CON.txt"),
    ] {
    ignore(check_gate(r, checks, id, deployment_zip(data, original, extra~), 3))
  }
  expect(!exists(r.root + "/escaped"), "Unexpected extracted member")
  ignore(
    check_gate(r, checks, "duplicate", duplicate_name(data, "plan.json"), 3),
  )
  ignore(check_gate(r, checks, "link_member", change_kind(data), 3))
  ignore(check_gate(r, checks, "corrupt", b"invalid archive", 3))
  guard data.find(b"plan.json") is Some(offset) else { fail("No plan") }
  let damaged = Bytes::makei(data.length(), i => {
    if i == offset + 9 {
      data[i] ^ b'\xff'
    } else {
      data[i]
    }
  })
  ignore(check_gate(r, checks, "broken_member", damaged, 3))
}
