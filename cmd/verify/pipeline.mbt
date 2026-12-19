///|
fn check_bundles(r : Release) -> Json raise {
  let checks : Map[String, Json] = Map([])
  let bad = load_bytes(sample(r, "bad"))
  let fixed = load_bytes(sample(r, "fixed"))
  let problem = check_gate(r, checks, "bad", bad, 1)
  expect(
    items(att(att(problem, "candidate"), "new_conflicts")).is_empty(),
    "Only the transition should conflict",
  )
  let clear = check_gate(r, checks, "fixed", fixed, 0)
  expect(att(clear, "complete") == true, "incomplete pass")
  packaging(r, checks)
  path_bundles(r, checks)
  variants(r, checks, bad)
  let missing = r.root + "/missing/receipt.json"
  ignore(
    r.command(["gate", "--bundle", sample(r, "fixed"), "--report", missing], 3),
  )
  expect(!exists(missing), "Unwritable receipt")
  checks["unwritable_receipt"] = { "exit_code": 3 }
  let summaries = Map([])
  for
    (id, words) in [
      (
        "bad",
        [
          "Conflicts blocked", "transition", "TCP 9090", "cockpit.socket:7", "20-move-port.conf:3",
          "Active pairs: 1 total, 1 new, 0 existing, 0 uncertain",
        ],
      ),
      (
        "fixed",
        ["Passed", "Coverage                complete", "Active pairs: 0 total"],
      ),
      (
        "stage-rebind-unverified-blocks",
        ["Coverage incomplete", "[unverified_rebind]", "candidate:"],
      ),
      (
        "receipt-retains-conflict-with-unverified-candidate",
        [
          "Conflicts blocked", "TCP 9090", "Coverage                incomplete",
          "[unverified_rebind]",
        ],
      ),
      ("parent_plan_root", ["Input error", "exit code `3`"]),
    ] {
    let rendered = r.command(["summary", r.root + "/" + id + ".json"], 0)
    for token in words {
      expect(rendered.contains(token), id + ": missing " + token)
    }
    for name in ["bundle_sha256", "cli_sha256"] {
      expect(rendered.contains(key(checks[id], name)), id + " missing digest")
    }
    summaries[id] = Json::string(rendered)
  }
  let modified = read_json(r.root + "/bad.json")
  let rollout = att(modified, "rollout")
  let first = att(
    items(att(att(rollout, "transition"), "new_conflicts"))[0],
    "first",
  )
  obj(att(att(first, "setting"), "source"))["path"] = "vendor/<socket>.socket"
  obj(att(att(rollout, "candidate"), "baseline"))["conflicts_omitted"] = 20
  let capped = r.root + "/capped.json"
  write_json(capped, modified)
  let rendered = r.command(["summary", capped], 0)
  expect(
    rendered.contains("Baseline: 20 pairs omitted") &&
    rendered.contains("vendor/&lt;socket&gt;.socket:7") &&
    !rendered.contains("<socket>"),
    "summary",
  )
  checks["receipt-conflict-totals-and-baseline-cap"] = { "pass": true }
  expect(checks.length() == 44, "Missing bundle cases")
  println("44 bundle checks evaluated")
  {
    "host": os_name(),
    "release_sha256": r.digest,
    "checks": Json::object(checks),
    "summaries": Json::object(summaries),
  }
}

///|
fn delivery(r : Release) -> Json raise {
  let runs : Map[String, Json] = Map([])
  let tool = hash(load_bytes(r.entry))
  for (name, code) in [("bad", 1), ("fixed", 0)] {
    let path = sample(r, name)
    let dir = r.root + "/run-" + name
    let digest = hash(load_bytes(path))
    ignore(r.command(["run", "--bundle", path, "--out", dir], code))
    let report = read_json(dir + "/receipt.json")
    expect(
      att(report, "exit_code") == @json.to_json(code) &&
      key(report, "cli_sha256") == tool &&
      key(report, "bundle_sha256") == digest,
      "Inconsistent " + name + " receipt",
    )
    let marker = dir + "/would-deploy.json"
    expect(exists(marker) == (code == 0), "Unexpected marker")
    let decision = if code == 0 { read_json(marker) } else { @json.null }
    if code == 0 {
      let expected : Json = {
        "decision": "would_deploy",
        "bundle_sha256": digest,
        "cli_sha256": tool,
      }
      expect(
        decision == expected,
        "Delivery bytes differ from the inspected input",
      )
    }
    runs[name] = { "gate": report, "release_marker": decision }
  }
  let passed = r.root + "/run-fixed/receipt.json"
  let file = sample(r, "fixed")
  let original = load_bytes(file)
  let zip = @zip.read_all(original[:])
  @deployment.store_entry(zip, "delivery.txt", b"changed after gate")
  let modified = @zip.write(zip)
  guard @bundle.read(modified) is Ok(value) && value.exit_code == 0 else {
    fail("Swap must itself be valid")
  }
  let changed = r.root + "/other.zip"
  write_bytes(changed, modified)
  let denied = r.root + "/replaced.json"
  ignore(
    r.command(
      ["release", "--bundle", changed, "--receipt", passed, "--marker", denied],
      3,
    ),
  )
  expect(!exists(denied), "Old receipt accepted for a different clear package")
  runs["changed_zip"] = { "exit_code": 3, "bundle_sha256": hash(modified) }
  let replacement = r.root + "/different.cjs"
  write_bytes(replacement, encode(text(load_bytes(r.entry)) + "\n"))
  ignore(
    r.command(
      ["release", "--bundle", file, "--receipt", passed, "--marker", denied],
      3,
      tool=replacement,
    ),
  )
  expect(!exists(denied), "Accepted receipt produced by another tool")
  runs["changed_tool"] = { "exit_code": 3 }
  let altered = read_json(passed)
  obj(att(altered, "rollout"))["unexpected"] = true
  let tampered = r.root + "/edited-receipt.json"
  write_json(tampered, altered)
  ignore(
    r.command(
      ["release", "--bundle", file, "--receipt", tampered, "--marker", denied],
      3,
    ),
  )
  expect(!exists(denied), "Accepted an edited receipt")
  runs["edited_receipt"] = { "exit_code": 3 }
  ignore(
    r.command(
      ["release", "--bundle", file, "--receipt", passed, "--marker", denied],
      0,
    ),
  )
  expect(
    key(read_json(denied), "bundle_sha256") == hash(original),
    "Passing receipt changed",
  )
  println("Delivery: 1/0/3, different CLI rejected")
  { "host": os_name(), "release_sha256": r.digest, "runs": Json::object(runs) }
}
