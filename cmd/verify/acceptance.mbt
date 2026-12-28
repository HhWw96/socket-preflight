///|
/// Comparing two reports is insufficient when both dropped the same case.
/// Bind each observation to the portable fixture, including the Linux-only pair.
fn validate_paths(result : Json, specs : Array[Json]) -> Unit raise {
  let checks = obj(att(result, "checks")).copy()
  let sensitive = att(result, "case_sensitive")
  expect(sensitive == true || sensitive == false, "Missing case probe")
  for spec in specs {
    let id = key(spec, "id")
    if id == "case-distinct-siblings" && sensitive == false {
      continue
    }
    expect(
      checks.get(id) == Some(att(spec, "expect")),
      "Missing or changed path observation: " + id,
    )
    checks.remove(id)
  }
  expect(checks.is_empty(), "Unexpected path observation")
}

///|
fn path_contract() -> Array[Json] raise {
  let cases = items(
    att(read_json("verification/contracts/paths.json"), "cases"),
  )
  path_observations(cases)
}

///|
/// Replay also checks the exit and stdout of a companion invocation that
/// establishes the exact parent spelling. Only named observations are reported.
fn path_observations(cases : Array[Json]) -> Array[Json] raise {
  let observations = cases.filter(spec => {
    spec is Object(fields) && fields.contains("expect")
  })
  expect(
    cases.length() == 26 && observations.length() == 25,
    "Path contract incomplete",
  )
  for spec in cases {
    expect(
      (key(spec, "id") == "paths-companion-24") == !obj(spec).contains("expect"),
      "Unexpected unreported path case",
    )
  }
  observations
}

///|
fn validate_debian(proof : Json, digest : String) -> Unit raise {
  expect(
    key(proof, "zip_sha256") == digest && att(proof, "fixture_only") == true,
    "Debian evidence does not belong to this release",
  )
  let steps = att(proof, "observations")
  let expected = [
    ("missing-recreation", 2, "unverified"),
    ("strict", 0, "verified"),
    ("strict-rejects-pause", 2, "unverified"),
    ("review", 2, "review_required"),
    ("confirmed", 0, "review_required"),
    ("swap", 3, "review_required"),
  ]
  expect(obj(steps).length() == expected.length(), "Incomplete Debian results")
  for (name, code, status) in expected {
    let step = att(steps, name)
    expect(
      att(step, "exit_code") == @json.to_json(code) &&
      key(step, "status") == status &&
      att(step, "would_deploy") == @json.to_json(code == 0),
      "Unexpected Debian outcome: " + name,
    )
  }
  let pause = key(att(steps, "review"), "bundle_sha256")
  expect(
    key(att(steps, "strict-rejects-pause"), "bundle_sha256") == pause &&
    key(att(steps, "confirmed"), "bundle_sha256") == pause &&
    key(att(steps, "swap"), "bundle_sha256") != pause,
    "Debian selection must refer to the reviewed package",
  )
}

///|
fn compare_paths(first : Json, second : Json) -> Json raise {
  let observations : Array[Json] = []
  let common : Map[String, Json] = Map([])
  let specs = path_contract()
  expect(
    att(first, "case_sensitive") != att(second, "case_sensitive"),
    "Need both case-sensitive and case-insensitive filesystems",
  )
  for result in [first, second] {
    validate_paths(result, specs)
    expect(
      key(result, "version") == "SocketPreflight v" + @preflight.version,
      "Version mismatch",
    )
    let checks = obj(att(result, "checks")).copy()
    let separate = checks.contains("case-distinct-siblings")
    expect(
      att(result, "case_sensitive") == @json.to_json(separate),
      "Platform-specific omission",
    )
    checks.remove("case-distinct-siblings")
    expect(checks.length() == 24, "Incomplete portable coverage")
    if common.is_empty() {
      for name, v in checks {
        common[name] = v
      }
    } else {
      for name, v in checks {
        expect(common.get(name) == Some(v), "Filesystem mismatch: " + name)
      }
    }
    observations.push({
      "host": att(result, "host"),
      "case_sensitive": att(result, "case_sensitive"),
      "archive_sha256": att(result, "archive_sha256"),
    })
  }
  expect(
    key(first, "host") != key(second, "host"),
    "Two independent platforms required",
  )
  println("24 portable observations matched")
  {
    "version": att(first, "version"),
    "portable_checks": common.length(),
    "matched": Json::object(common),
    "observations": Json::array(observations),
  }
}

///|
fn validate_repair(proof : Json, digest : String, cli : String) -> Json raise {
  let handoffs : Json = {
    "automatic-recheck": 0,
    "review-only": 2,
    "confirmed": 0,
    "changed-clear-zip": 3,
    "comparison-is-not-a-receipt": 3,
  }
  expect(
    key(proof, "archive_sha256") == digest && key(proof, "cli_sha256") == cli,
    "Repair digest mismatch",
  )
  let checks = att(proof, "checks")
  expect(obj(checks).length() == 31, "Missing repair evidence")
  for name, code in obj(handoffs) {
    expect(att(checks, name) == code, "Repair outcome differs: " + name)
  }
  handoffs
}

///|
fn summarize_evidence(
  output : String,
  digest : String,
  cli : String,
) -> Json raise {
  let reports = Map([])
  let hashes : Map[String, Json] = Map([])
  for
    id in [
      "debian", "release", "licenses", "case-paths", "bundle-gate", "pipeline", "repair-checks",
    ] {
    let file = id + ".json"
    let bytes = load_bytes(output + "/" + file)
    reports[id] = @json.parse(text(bytes))
    hashes[file] = Json::string(hash(bytes))
  }
  validate_debian(reports["debian"], digest)
  validate_paths(reports["case-paths"], path_contract())
  let repair = reports["repair-checks"]
  let handoffs = validate_repair(repair, digest, cli)
  let commands = att(reports["release"], "cli")
  let rollout = att(reports["release"], "rollout")
  let paths = reports["case-paths"]
  for report in [commands, rollout, paths] {
    expect(
      key(report, "archive_sha256") == digest &&
      key(report, "version") == "SocketPreflight v" + @preflight.version,
      "Incorrect release or version",
    )
  }
  for name in ["licenses", "bundle-gate", "pipeline"] {
    expect(key(reports[name], "release_sha256") == digest, "Wrong ZIP: " + name)
  }
  let audit = reports["licenses"]
  let runs = att(reports["pipeline"], "runs")
  for (name, code) in [("bad", 1), ("fixed", 0)] {
    let receipt = att(att(runs, name), "gate")
    let sample = att(att(audit, "samples"), "samples/debian-" + name + ".zip")
    expect(
      att(receipt, "bundle_sha256") == att(sample, "sha256") &&
      key(receipt, "cli_sha256") == cli &&
      att(receipt, "exit_code") == @json.to_json(code) &&
      key(att(receipt, "rollout"), "version") == @preflight.version,
      "Inconsistent " + name + " receipt",
    )
  }
  for mismatch in ["changed_zip", "changed_tool", "edited_receipt"] {
    expect(
      att(att(runs, mismatch), "exit_code") == 3,
      "Expected rejection: " + mismatch,
    )
  }
  let checks = obj(att(reports["bundle-gate"], "checks"))
  let skipped : Array[String] = []
  for name, row in checks {
    if obj(row).get("status") == Some("skipped") {
      skipped.push(name)
    }
  }
  let totals = att(commands, "totals")
  if os_name() != "Windows" {
    expect(
      skipped.is_empty() && att(totals, "pass") == 79,
      "Missing link checks",
    )
  }
  let plans = obj(att(rollout, "checks")).length()
  let negatives = obj(att(audit, "regressions")).length()
  expect(
    plans == 58 && checks.length() == 44 && negatives == 12,
    "Coverage regression",
  )
  {
    "tag": "v" + @preflight.version,
    "zip_sha256": digest,
    "cli_sha256": cli,
    "cli": totals,
    "rollout_checks": plans,
    "bundle_checks_passed": checks.length() - skipped.length(),
    "bundle_skips": @json.to_json(skipped),
    "case_sensitive": att(paths, "case_sensitive"),
    "path_checks": obj(att(paths, "checks")).length(),
    "license_regressions": negatives,
    "repair_checks": obj(att(repair, "checks")).length(),
    "repair_handoffs": handoffs,
    "gate_exit_codes": { "bad": 1, "fixed": 0, "changed_zip": 3 },
    "report_sha256": Json::object(hashes),
  }
}

///|
fn check_report_binding(
  output : String,
  digest : String,
  cli : String,
) -> Unit raise {
  for (archive, tool) in [("wrong", cli), (digest, "wrong")] {
    let rejected = try {
      ignore(summarize_evidence(output, archive, tool))
      false
    } catch {
      _ => true
    }
    expect(rejected, "Mixed reports accepted")
  }
  for change in ["wrong ZIP", "false approval", "wrong selection", "lost step"] {
    let report = read_json(output + "/debian.json")
    let steps = obj(att(report, "observations"))
    match change {
      "wrong ZIP" => obj(report)["zip_sha256"] = "other"
      "false approval" => obj(steps["review"])["would_deploy"] = true
      "wrong selection" =>
        obj(steps["confirmed"])["bundle_sha256"] = att(
          steps["swap"],
          "bundle_sha256",
        )
      _ => steps.remove("missing-recreation")
    }
    let refused = try {
      validate_debian(report, digest)
      false
    } catch {
      _ => true
    }
    expect(refused, "Inconsistent Debian proof accepted: " + change)
  }
  for name in ["cli_sha256", "archive_sha256", "checks"] {
    let repair = read_json(output + "/repair-checks.json")
    if name == "checks" {
      obj(att(repair, name))["changed-clear-zip"] = 0
    } else {
      obj(repair)[name] = "wrong"
    }
    let refused = try {
      ignore(validate_repair(repair, digest, cli))
      false
    } catch {
      _ => true
    }
    expect(refused, "Inconsistent repair evidence accepted: " + name)
  }
}

///|
fn run_acceptance(
  bytes : Bytes,
  expected : String,
  output : String,
) -> Unit raise {
  checked_release(bytes, expected)
  let digest = hash(bytes)
  write_json(output + "/licenses.json", audit(bytes))
  let roots : Array[String] = []
  defer (for dir in roots {
    clean_temp(dir)
  })
  let fresh = fn() -> Release raise {
    let root = temp_root()
    roots.push(root)
    extract(bytes, root)
  }
  let initial = fresh()
  write_json(output + "/debian.json", verify_debian(initial))
  let cli = hash(load_bytes(initial.entry))
  let commands = replay(initial, "cli")
  let rollout = replay(fresh(), "rollout")
  write_json(output + "/release.json", { "cli": commands, "rollout": rollout })
  write_json(output + "/case-paths.json", replay(fresh(), "paths"))
  write_json(
    output + "/repair-checks.json",
    check_repairs(fresh(), Some(output + "/observations")),
  )
  write_json(output + "/bundle-gate.json", check_bundles(fresh()))
  write_json(output + "/pipeline.json", delivery(fresh()))
  check_report_binding(output, digest, cli)
  let summary = summarize_evidence(output, digest, cli)
  write_json(output + "/acceptance.json", summary)
  println("Verified " + digest)
}

///|
fn source(output : String) -> Unit raise {
  let bytes = build_release()
  for
    wrong in [
      "abcdef", "0000000000000000000000000000000000000000000000000000000000000000",
      "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
    ] {
    let denied = try {
      checked_release(bytes, wrong)
      false
    } catch {
      _ => true
    }
    expect(denied, "Accepted incorrect or malformed SHA-256")
  }
  check_consumer()
  run_acceptance(bytes, hash(bytes), output)
}
