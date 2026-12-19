///|
fn digest_text(text : String) -> String {
  sha(@utf8.encode(text[:]))
}

///|
fn deploy_gate(bytes : Bytes, tool : String) -> (Json, Int32) raise {
  let checked = match @bundle.read(bytes) {
    Ok(value) => value
    Err(message) => fail(message)
  }
  let (result, code) = (checked.report, checked.exit_code)
  if code == 0 &&
    (attr(result, "complete") != true || field(result, "status") != "clear") {
    fail("Incomplete result")
  }
  (
    {
      "schema_version": 1,
      "bundle_sha256": sha(bytes),
      "cli_sha256": tool,
      "exit_code": code,
      "rollout": result,
    },
    code,
  )
}

///|
fn check_artifact(
  path : String,
  cli : String,
  report : String,
  marker : String,
  expected? : Json,
) -> Unit raise {
  let receipt = document(bounded(report))
  let scan = attr(receipt, "rollout")
  let snapshot = bounded(path)
  let bundle = sha(snapshot)
  let tool = sha(bounded(cli))
  if (expected is Some(value) && receipt != value) ||
    attr(receipt, "schema_version") != 1 ||
    attr(receipt, "exit_code") != 0 ||
    attr(scan, "exit_code") != 0 ||
    attr(scan, "complete") != true ||
    field(scan, "status") != "clear" ||
    field(scan, "version") != @preflight.version ||
    field(receipt, "bundle_sha256") != bundle ||
    field(receipt, "cli_sha256") != tool {
    fail("No passing receipt for these deployment ZIP and CLI bytes")
  }
  if expected is None {
    let (actual, exit) = deploy_gate(snapshot, tool)
    if exit != 0 || actual != receipt || bounded(path) != snapshot {
      fail("Standalone release requires a reproducible passing receipt")
    }
  }
  save(marker, {
    "decision": "would_deploy",
    "bundle_sha256": bundle,
    "cli_sha256": tool,
  })
}

///|
fn rehearse(
  original : Bytes,
  proposed : Bytes,
  tool : String,
  out : String,
  opts : Map[String, String],
) -> Int32 raise {
  let unit = opts["--unit"]
  let strategy = opts.contains("--strategy")
  let (analysis, code, ready) = if strategy {
    let names = match opts.get("--allow-interruption") {
      None => []
      Some(text) => text.split(",").map(s => s.to_owned()).collect()
    }
    let r = match @bundle.compare_strategy(original, proposed, unit, names) {
      Ok(value) => value
      Err(reason) => fail(reason)
    }
    (
      @json.to_json(r),
      r.exit_code,
      r.status == "review_required" &&
      r.complete &&
      r.differences.is_empty() &&
      !r.affected.is_empty() &&
      r.affected.all(n => r.permitted.contains(n)),
    )
  } else {
    let r = match @bundle.compare_repairs(original, proposed, unit) {
      Ok(value) => value
      Err(reason) => fail(reason)
    }
    (@json.to_json(r), r.exit_code, false)
  }
  let fields : Map[String, Json] = {
    "kind": "repair-comparison",
    "unit": unit,
    "original_sha256": sha(original),
    "proposed_sha256": sha(proposed),
    "tool_sha256": tool,
    "analysis": analysis,
  }
  let comparison = Json::object(fields)
  let key = digest_text(comparison.stringify())
  if ready {
    fields["review_id"] = Json::string(key)
  }
  save(out + "/comparison.json", comparison)
  if opts.get("--accept") is Some(accepted) {
    if !ready || accepted != key {
      fail("Selection does not match these inputs")
    }
    save(out + "/selection.json", {
      "kind": "strategy-selection",
      "review_id": key,
      "proposed_sha256": sha(proposed),
      "affected": attr(analysis, "affected"),
    })
    return 0
  }
  if ready {
    println("Inspect comparison.json before selecting a strategy.")
  }
  code
}

///|
fn dispatch_gate(
  cmd : String,
  args : ArrayView[String],
  cli : String,
) -> Int32 raise {
  if cmd == "summary" && args.length() == 1 {
    summarize(document(bounded(args[0])))
    return 0
  }
  let (required, optional) = match cmd {
    "package" => (["--output"], ["--input", "--plan"])
    "gate" => (["--bundle", "--report"], ["--cli"])
    "run" => (["--bundle", "--out"], ["--cli"])
    "release" => (["--bundle", "--receipt", "--marker"], ["--cli"])
    "repair-gate" =>
      (
        ["--original", "--proposed", "--unit", "--out"],
        ["--strategy", "--allow-interruption", "--accept", "--cli"],
      )
    _ => fail("Expected a receipt path")
  }
  let opts : Map[String, String] = Map([])
  let mut i = 0
  while i < args.length() {
    let key = args[i]
    if opts.contains(key) ||
      (!required.contains(key) && !optional.contains(key)) {
      fail("Duplicate or unknown flag \{key}")
    }
    i += 1
    if key == "--strategy" {
      opts[key] = "true"
      continue
    }
    if i == args.length() || args[i].is_empty() || args[i].has_prefix("--") {
      fail("Missing value for \{key}")
    }
    opts[key] = args[i]
    i += 1
  }
  if required.any(k => !opts.contains(k)) {
    fail("Required flags: " + required.join(", "))
  }
  if cmd == "package" {
    if opts.length() != 2 {
      fail("Choose --input or --plan")
    }
    package_zip(opts)
    return 0
  }
  if cmd == "gate" {
    let mut identity : Json = @json.null
    let mut tool : Json = @json.null
    let (receipt, code) = try {
      let bytes = bounded(opts["--bundle"])
      identity = Json::string(sha(bytes))
      let actual = sha(bounded(cli))
      if sha(bounded(opts.get("--cli").unwrap_or(cli))) != actual {
        fail("Different CLI")
      }
      tool = Json::string(actual)
      deploy_gate(bytes, actual)
    } catch {
      e => {
        let reason = e.to_string()
        stderr(reason)
        let rejected : Json = {
          "schema_version": 1,
          "bundle_sha256": identity,
          "cli_sha256": tool,
          "exit_code": 3,
          "rollout": @json.null,
          "error": reason,
        }
        (rejected, 3)
      }
    }
    save(opts["--report"], receipt)
    return code
  }
  let tool = sha(bounded(cli))
  if sha(bounded(opts.get("--cli").unwrap_or(cli))) != tool {
    fail("Different CLI")
  }
  if cmd == "release" {
    check_artifact(opts["--bundle"], cli, opts["--receipt"], opts["--marker"])
    return 0
  }
  let out = opts["--out"]
  ignore(info(out, "create"))
  let path = if cmd == "run" { opts["--bundle"] } else { opts["--proposed"] }
  let bytes = bounded(path)
  if cmd == "repair-gate" {
    let original = bounded(opts["--original"])
    let result = rehearse(original, bytes, tool, out, opts)
    if result != 0 {
      return result
    }
    if bounded(opts["--original"]) != original {
      fail("Original changed")
    }
  }
  let (receipt, code) = deploy_gate(bytes, tool)
  let report = out + "/receipt.json"
  save(report, receipt)
  if code == 0 {
    check_artifact(
      path,
      cli,
      report,
      out + "/would-deploy.json",
      expected=receipt,
    )
  }
  code
}
