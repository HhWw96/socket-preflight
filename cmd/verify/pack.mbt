///|
extern "js" fn sparse(path : String) -> Unit =
  #| p=>{const fs=process.getBuiltinModule("fs");fs.writeFileSync(p,"");fs.truncateSync(p,65*1024*1024)}

///|
extern "js" fn touch(path : String) -> Unit =
  #| p=>process.getBuiltinModule("fs").utimesSync(p,1700000000,1700000000)

///|
fn Release::pack(
  self : Release,
  mode : String,
  input : String,
  output : String,
  code : Int32,
) -> Unit raise {
  let existed = exists(output)
  let stdout = self.command(["package", mode, input, "--output", output], code)
  if code == 0 {
    expect(
      stdout.trim().to_owned() == hash(load_bytes(output)),
      "Output digest for " + input,
    )
  } else if !existed {
    expect(!exists(output), "Refused package was written")
  }
}

///|
fn packaging(r : Release, checks : Map[String, Json]) -> Unit raise {
  let dir = r.root
  let ok : Json = { "pass": true }
  for (label, code) in [("bad", 1), ("fixed", 0)] {
    let bytes = load_bytes(sample(r, label))
    let source = dir + "/selected-" + label
    unpack_fixture(bytes, source)
    let plan = source + "/upgrade.json"
    copy_file(source + "/plan.json", plan)
    let zip = source + "/deployment.zip"
    if code == 1 {
      sparse(source + "/build-output.bin")
      r.pack("--input", source, dir + "/oversized.zip", 3)
    }
    r.pack("--plan", plan, zip, 0)
    let first = load_bytes(zip)
    let z = @zip.read_all(first[:])
    for e in @zip.read_all(bytes[:]).entries() {
      if !e.name().has_suffix("/") {
        expect(
          content(z, e.name()) == e.data().to_owned(),
          "Lost source or notice " + e.name(),
        )
      }
    }
    expect(
      z.get("upgrade.json") is None && z.get("build-output.bin") is None,
      "Included unrelated data",
    )
    ignore(check_gate(r, checks, "plan-zip-" + label, first, code))
    r.pack("--plan", plan, zip, 3)
    expect(first == load_bytes(zip), "Overwrote deployment")
    for folder in ["before", "notices"] {
      r.pack("--plan", plan, source + "/" + folder + "/generated.zip", 3)
    }
    checks["plan-zip-preserves-licenses-" + label] = ok
  }
  let tree = dir + "/selected-fixed"
  let path = tree + "/upgrade.json"
  let plan = read_json(path)
  let before = att(plan, "baseline")
  let env = att(plan, "environment")
  let checkpoint : Json = {
    "name": "repeated",
    "root": "before",
    "units": att(before, "units"),
  }
  let named : Json = {
    "schema_version": 2,
    "environment": env,
    "baseline": before,
    "candidate": att(plan, "candidate"),
    "checkpoints": [
      checkpoint,
      { "name": "retired", "root": "before/retired", "units": [] },
    ],
  }
  make_dir(tree + "/before/retired")
  write_json(path, named)
  let packed = load_bytes(r.pack_plan(path, "nested"))
  let z = @zip.read_all(packed[:])
  for wanted in ["before/", "before/retired/"] {
    let mut count = 0
    for entry in z.entries() {
      if entry.name() == wanted {
        count += 1
      }
    }
    expect(count == 1, wanted)
  }
  ignore(check_gate(r, checks, "plan-zip-repeated-and-nested-roots", packed, 0))
  let rejected = dir + "/rejected.zip"
  for
    spelling in [
      "before/missing", "../outside", ".", "Before", "before/Retired", "BEFORE/retired",
    ] {
    obj(named)["candidate"] = { "root": spelling, "units": [] }
    write_json(path, named)
    r.pack("--plan", path, rejected, 3)
  }
  obj(named)["candidate"] = att(plan, "candidate")
  write_bytes(
    path,
    encode("{\"schema_version\":2," + named.stringify()[1:].to_owned()),
  )
  r.pack("--plan", path, rejected, 3)
  write_json(path, named)
  r.pack("--plan", tree + "/Upgrade.json", rejected, 3)
  r.pack("--plan", dir + "/SELECTED-FIXED/upgrade.json", rejected, 3)
  r.pack("--input", dir + "/SELECTED-FIXED", rejected, 3)
  checks["plan-zip-paths-and-no-overwrite"] = ok
  checks["plan-zip-literal-name-validation"] = ok
  checks["package-input-root-spelling"] = ok
  let link = "plan-zip-link-component"
  if link_to(tree + "/linked-stage", tree + "/before", true) {
    obj(named)["candidate"] = { "root": "linked-stage/retired", "units": [] }
    write_json(path, named)
    r.pack("--plan", path, rejected, 3)
    checks[link] = ok
  } else {
    expect(os_name() == "Windows", link)
    checks[link] = { "status": "skipped" }
  }
  let source = dir + "/prepared"
  unpack_fixture(load_bytes(sample(r, "fixed")), source)
  make_dir(source + "/empty")
  let first = dir + "/repeat.zip"
  let second = dir + "/again.zip"
  r.pack("--input", source, first, 0)
  touch(source + "/plan.json")
  r.pack("--input", source, second, 0)
  r.pack("--input", source, first, 3)
  let data = load_bytes(first)
  expect(
    data == load_bytes(second) &&
    @zip.read_all(data[:]).get("empty/") is Some(_),
    "repeatable package",
  )
  ignore(check_gate(r, checks, "repacked-fixed", data, 0))
  checks["package-repeatable-and-no-overwrite"] = ok
  let invalid = read_json(source + "/plan.json")
  obj(att(invalid, "candidate"))["root"] = "missing"
  write_json(source + "/plan.json", invalid)
  r.pack("--input", source, rejected, 3)
  checks["package-validates-stage-roots"] = ok
}

///|
fn path_bundles(r : Release, checks : Map[String, Json]) -> Unit raise {
  let specs = items(
    att(read_json("verification/contracts/paths.json"), "cases"),
  )
  for i in 0..<6 {
    let spec = specs[i]
    let name = key(spec, "id")
    let expected = att(spec, "expect")
    let folder = r.root + "/literal-" + name
    expect(prepare_case(spec, folder), "literal case")
    make_dir(folder + "/before")
    let units : Array[String] = []
    for unit, _ in obj(att(expected, "units")) {
      units.push(unit)
    }
    let path = folder + "/plan.json"
    write_json(path, {
      "schema_version": 2,
      "policy": "require-clear",
      "checkpoints": [],
      "environment": { "ipv6": "enabled", "bindv6only": "0" },
      "baseline": { "root": "before", "units": [] },
      "candidate": { "root": name, "units": @json.to_json(units) },
    })
    let id = "literal-deployment-" + name
    let archive = load_bytes(r.pack_plan(path, id + "-prepared"))
    let result = check_gate(
      r,
      checks,
      id,
      archive,
      if att(spec, "exit") == 1 {
        1
      } else {
        0
      },
    )
    let scan = att(att(result, "candidate"), "candidate")
    expect(observe_paths(scan) == expected, id)
  }
  for
    (label, target, cli) in [
      ("gate-bundle-root-spelling", r.root + "/samples/DEBIAN-BAD.ZIP", r.entry),
      (
        "gate-cli-root-spelling",
        sample(r, "bad"),
        r.root + "/SOCKET-PREFLIGHT-V" + @preflight.version + ".CJS",
      ),
    ] {
    let path = r.root + "/" + label + ".json"
    ignore(
      r.command(["gate", "--cli", cli, "--bundle", target, "--report", path], 3),
    )
    let result = read_json(path)
    expect(
      att(result, "rollout") == @json.null &&
      key(result, "error").contains("exact spelling"),
      label,
    )
    checks[label] = { "pass": true }
  }
}
