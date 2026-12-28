///|
fn path_report_fixture(sensitive : Bool) -> (Json, Array[Json]) {
  let pair : Json = {
    "exit_code": 1,
    "fragments": ["Peer.socket", "peer.socket"],
  }
  let checks : Map[String, Json] = { "fragment-case": { "exit_code": 1 } }
  if sensitive {
    checks["case-distinct-siblings"] = pair
  }
  let report : Json = {
    "case_sensitive": @json.to_json(sensitive),
    "checks": Json::object(checks),
  }
  let specs : Array[Json] = [
    { "id": "fragment-case", "expect": { "exit_code": 1 } },
    {
      "id": "case-distinct-siblings",
      "expect": { "exit_code": 1, "fragments": ["Peer.socket", "peer.socket"] },
    },
  ]
  (report, specs)
}

///|
test "validate observations on both filesystem types" {
  for sensitive in [false, true] {
    let (report, specs) = path_report_fixture(sensitive)
    validate_paths(report, specs)
    // Validation may be repeated without consuming the evidence.
    validate_paths(report, specs)
  }
}

///|
test "a changed sibling conflict cannot pass on the strength of its name" {
  let (report, specs) = path_report_fixture(true)
  let sibling = att(att(report, "checks"), "case-distinct-siblings")
  obj(sibling)["exit_code"] = 0
  let refused = try {
    validate_paths(report, specs)
    false
  } catch {
    _ => true
  }
  assert_true(refused)
}

///|
test "reject a substituted case even if both hosts retain the expected count" {
  for sensitive in [false, true] {
    let (report, specs) = path_report_fixture(sensitive)
    let checks = obj(att(report, "checks"))
    checks.remove("fragment-case")
    checks["unrelated"] = { "exit_code": 1 }
    let refused = try {
      validate_paths(report, specs)
      false
    } catch {
      _ => true
    }
    assert_true(refused)
  }
}

///|
test "only the companion invocation may be absent from path observations" {
  let specs : Array[Json] = Array::makei(25, i => {
    "id": Json::string("observation-" + i.to_string()),
    "expect": { "exit_code": 1 },
  })
  specs.push({ "id": "paths-companion-24" })
  assert_eq(path_observations(specs).length(), 25)
  obj(specs[0]).remove("expect")
  obj(specs[25])["expect"] = { "exit_code": 0 }
  let refused = try {
    ignore(path_observations(specs))
    false
  } catch {
    _ => true
  }
  assert_true(refused)
}
