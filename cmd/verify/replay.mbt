///|
/// Recreate only the changed files for an ordered sequence. Preserve empty
/// roots, invalid UTF-8, and symbolic links. A skipped link is reported.
fn prepare_case(spec : Json, root : String) -> Bool raise {
  guard obj(spec).get("files") is Some(changes) else { return true }
  for name, value in obj(changes) {
    let path = root + "/" + name
    match value {
      String(data) =>
        write_bytes(path, encode(data.replace_all(old="@ROOT@", new=root)))
      Array([String("dir")]) => make_dir(path)
      Array([String("base64"), String(data)]) => write_bytes(path, base64(data))
      Array([String("link"), String(target), dir]) =>
        if !link_to(path, root + "/" + target, dir == true) {
          return false
        }
      _ => fail("Unsupported fixture " + name)
    }
  }
  true
}

///|
/// Only the tool version and the temporary SARIF source root are variable.
/// Require the same locations, rule IDs, issue details and report bodies.
fn normalized(stdout : String) -> String raise {
  let mut value = stdout
    .trim()
    .to_owned()
    .replace_all(old=@preflight.version, new="@VER@")
  if value.contains("originalUriBaseIds") {
    let run = items(att(@json.parse(value), "runs"))[0]
    let location = key(att(att(run, "originalUriBaseIds"), "%SRCROOT%"), "uri")
    expect(
      location.has_prefix("file:///") && location.has_suffix("/"),
      "Invalid SARIF base",
    )
    value = value.replace_all(old=location, new="file:///@ROOT@/")
  }
  value
}

///|
fn observe_paths(report : Json) -> Json raise {
  let units = Map([])
  for unit in items(att(report, "units")) {
    let plan = att(unit, "plan")
    let listeners : Array[Json] = []
    for listener in items(att(unit, "comparable_listeners")) {
      listeners.push(att(listener, "endpoint"))
    }
    units[key(unit, "name")] = Json::object({
      "fragment": att(plan, "fragment"),
      "drop_ins": att(plan, "drop_ins"),
      "listeners": Json::array(listeners),
    })
  }
  { "exit_code": att(report, "exit_code"), "units": Json::object(units) }
}

///|
fn verify_trace(path : String, evidence : Json, field : String) -> Unit raise {
  expect(
    hash(load_bytes("verification/" + path + ".jsonl")) == key(evidence, field),
    "Independent systemd evidence changed for " + path,
  )
}

///|
fn replay(release : Release, suite : String) -> Json raise {
  let data = read_json("verification/contracts/" + suite + ".json")
  let root = release.root
  write_bytes(root + "/CaseSensitivity", b"probe")
  let sensitive = !exists(root + "/casesensitivity")
  let results : Array[Json] = []
  let checks : Map[String, Json] = Map([])
  let mut skipped = 0
  let mut passed = 0
  let mut links = true
  for spec in items(att(data, "cases")) {
    let id = key(spec, "id")
    if id == "case-distinct-siblings" && !sensitive {
      continue
    }
    if !links && id == "shared-directory-link-is-never-followed" {
      continue
    }
    if !prepare_case(spec, root) {
      expect(
        os_name() == "Windows" && id == "links-are-not-followed",
        "Cannot create link for " + id,
      )
      results.push({
        "case": id,
        "status": "skipped",
        "reason": "missing Windows link privilege",
      })
      links = false
      skipped += 1
      continue
    }
    let args = [release.entry]
    for item in items(att(spec, "argv")) {
      args.push(str(item).replace_all(old="@ROOT@", new=root))
    }
    let r = invoke("node", FixedArray::makei(args.length(), i => args[i]), root)
    let status = att(spec, "exit")
    expect(
      r[0] == status.stringify() && r[2] == "",
      id + ": unexpected exit " + r[0] + " " + r[2] + " " + r[1],
    )
    let stdout = normalized(r[1])
    let digest = hash(encode(stdout))
    expect(
      digest == key(spec, "stdout"),
      id + " stdout differs: " + digest + "\n" + stdout,
    )
    if obj(spec).get("expect") is Some(expected) {
      if obj(expected).get("exit_code") is Some(code) {
        expect(code == status, id + " exit")
      }
      if suite == "cli" {
        results.push(expected)
      } else if suite == "paths" && obj(expected).contains("units") {
        let observation = observe_paths(@json.parse(stdout))
        expect(observation == expected, id + " listener/source mismatch")
        checks[id] = observation
      } else {
        checks[id] = expected
      }
      passed += 1
    }
  }
  let evidence = att(data, "evidence")
  let fields : Map[String, Json] = {
    "host": Json::string(os_name()),
    "version": Json::string(release.version),
    "archive_sha256": Json::string(release.digest),
    "node": Json::string(node_version()),
  }
  if suite == "cli" {
    expect(passed == (if links { 79 } else { 77 }), "CLI coverage changed")
    verify_trace(
      "v0.0.1-systemd-linux",
      att(evidence, "linux_manager_cross_check"),
      "report_sha256",
    )
    let extra = items(att(evidence, "extended_linux_cross_checks"))
    verify_trace("v0.0.2-systemd-linux", extra[0], "report_sha256")
    verify_trace("v0.0.3-systemd-linux", extra[1], "report_sha256")
    for k, v in obj(evidence) {
      fields[k] = v
    }
    fields["results"] = Json::array(results)
    fields["totals"] = if skipped == 0 {
      { "pass": passed }
    } else {
      { "pass": passed, "skip": skipped }
    }
  } else {
    fields["checks"] = Json::object(checks)
    if suite == "paths" {
      expect(
        checks.length() == (if sensitive { 25 } else { 24 }),
        "Path coverage changed",
      )
      fields["case_sensitive"] = @json.to_json(sensitive)
    } else {
      expect(checks.length() == 58, "Rollout coverage changed")
      let trace = att(evidence, "systemd")
      verify_trace("v0.0.8-rollout-systemd", trace, "sha256")
      fields["systemd"] = trace
    }
  }
  println("\{suite}: \{passed} passed, \{skipped} skipped")
  Json::object(fields)
}
