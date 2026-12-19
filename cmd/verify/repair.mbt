///|
fn check_repairs(r : Release, evidence : String?) -> Json raise {
  let sample = r.root + "/examples/rollout/"
  let bad = sample + "bad.json"
  let fixed = sample + "repair.json"
  let pause = sample + "pause.json"
  let checks : Map[String, Json] = Map([])
  let unit = "next.socket"
  let old = "legacy.socket"
  for
    (name, code) in [
      ("equivalent-goal", 0),
      ("missing-recreation", 2),
      ("changed-goal", 2),
      ("removed-transition", 2),
      ("lost-participant", 2),
      ("wrong-unit", 2),
      ("changed-policy", 2),
      ("no-source-conflict", 2),
      ("still-conflicting", 1),
      ("invalid-plan", 3),
      ("moved-lines", 0),
      ("added-listener", 2),
      ("duplicate-listener", 2),
      ("uncovered-socket", 2),
      ("recreated-inactive-unit", 3),
      ("duplicate-recreation", 3),
    ] {
    let plan = read_json(if name == "still-conflicting" { bad } else { fixed })
    let data = obj(plan)
    let candidate = obj(data["candidate"])
    let mut original = bad
    let mut target = unit
    match name {
      "missing-recreation" => candidate.remove("rebind_units")
      "changed-goal" => candidate["root"] = "temporary"
      "removed-transition" => data["checkpoints"] = []
      "lost-participant" => obj(items(data["checkpoints"])[0])["units"] = [unit]
      "wrong-unit" => target = old
      "changed-policy" => data["policy"] = "require-clear"
      "no-source-conflict" => original = fixed
      "invalid-plan" => data["invalid_field"] = true
      "recreated-inactive-unit" => candidate["rebind_units"] = [old]
      "duplicate-recreation" => candidate["rebind_units"] = [unit, unit]
      "equivalent-goal" | "still-conflicting" => ()
      _ => {
        let extra = match name {
          "added-listener" => "ListenStream=127.0.0.1:45393\n"
          "duplicate-listener" => "ListenStream=127.0.0.1:45392\n"
          "uncovered-socket" => "ListenStream=/tmp/demo.sock\n"
          _ => ""
        }
        let path = "/usr/lib/systemd/system/"
        for u in [old, unit] {
          let src = sample + "temporary" + path + u
          let dest = sample + "edited" + path + u
          if u == old {
            copy_file(src, dest)
          } else {
            write_bytes(
              dest,
              encode(
                "# moved\n" +
                text(load_bytes(src)).trim().to_owned() +
                "\n" +
                extra,
              ),
            )
          }
        }
        obj(items(data["checkpoints"])[0])["root"] = "edited"
      }
    }
    let path = sample + name + ".json"
    write_json(path, plan)
    let report = @json.parse(
      r.command(
        [
          "repair", "--original", original, "--proposed", path, "--unit", target,
          "--json",
        ],
        code,
      ),
    )
    expect(att(report, "exit_code") == @json.to_json(code), name)
    checks[name] = att(report, "status")
    if name == "equivalent-goal" {
      let stage = items(att(report, "stages"))[0]
      expect(
        checks[name] == "verified" &&
        att(report, "complete") == true &&
        att(items(att(stage, "resolved"))[0], "port") == 45391,
        name,
      )
    }
    if name == "missing-recreation" {
      let steps = items(att(report, "timeline"))
      let pending = items(att(steps[steps.length() - 1], "pending"))
      expect(att(pending[0], "since") == "candidate", name)
    }
    if name == "uncovered-socket" {
      expect(att(report, "complete") == false, name)
    }
  }
  let source = r.pack_plan(bad, "original")
  let dest = r.pack_plan(fixed, "repair")
  let gap = r.pack_plan(sample + "missing-recreation.json", "pending")
  let choice = r.pack_plan(pause, "pause")
  let original_bytes = load_bytes(source)
  verify_constraints(original_bytes, load_bytes(dest), load_bytes(choice))
  for (path, code) in [(source, 1), (dest, 0), (gap, 2)] {
    let bytes = load_bytes(path)
    guard @bundle.compare_repairs(original_bytes, bytes, unit) is Ok(proof) &&
      proof.exit_code == code else {
      fail("Library repair differs for " + path)
    }
  }
  let cli = r.entry
  let auto = gate(r, checks, "automatic-recheck", source, dest, [], 0, cli)
  let comparison = auto + "/comparison.json"
  expect(
    att(att(read_json(comparison), "analysis"), "status") == "verified",
    "strict outcome",
  )
  ignore(gate(r, checks, "same-conflict", source, source, [], 1, cli))
  ignore(gate(r, checks, "no-recreation", source, gap, [], 2, cli))
  ignore(gate(r, checks, "no-proof", dest, dest, [], 2, cli))
  let wrong = r.root + "/wrong.json"
  ignore(
    r.command(
      ["release", "--bundle", dest, "--receipt", comparison, "--marker", wrong],
      3,
    ),
  )
  expect(!exists(wrong), "Comparison used as a receipt")
  checks["comparison-is-not-a-receipt"] = 3
  let both = old + "," + unit
  for
    (name, allow) in [
      ("no-allowance", ""),
      ("partial-allowance", unit),
      ("review", both),
    ] {
    let args = [
      "repair", "--original", bad, "--proposed", pause, "--unit", unit, "--strategy",
    ]
    if allow != "" {
      args.append(["--allow-interruption", allow])
    }
    args.push("--json")
    let result = @json.parse(r.command(args, 2))
    let wanted = if allow == both { "review_required" } else { "unverified" }
    expect(
      key(result, "status") == wanted && att(result, "affected") == [old, unit],
      name,
    )
    let names = if allow == "" {
      []
    } else {
      allow.split(",").map(x => x.to_owned()).collect()
    }
    guard @bundle.compare_strategy(
        original_bytes,
        load_bytes(choice),
        unit,
        names,
      )
      is Ok(proof) &&
      proof.status == wanted &&
      proof.exit_code == 2 else {
      fail(name + " library disagreement")
    }
    checks[name] = att(result, "status")
  }
  let strategy = ["--strategy", "--allow-interruption", both]
  let review = gate(r, checks, "review-only", source, choice, strategy, 2, cli)
  let id = key(read_json(review + "/comparison.json"), "review_id")
  let confirm = ["--strategy", "--allow-interruption", both, "--accept", id]
  let approved = gate(r, checks, "confirmed", source, choice, confirm, 0, cli)
  expect(
    key(read_json(approved + "/selection.json"), "review_id") == id,
    "selection",
  )
  ignore(
    gate(
      r,
      checks,
      "not-reviewed",
      source,
      choice,
      [
        "--strategy", "--allow-interruption", both, "--accept", "0000000000000000000000000000000000000000000000000000000000000000",
      ],
      3,
      cli,
    ),
  )
  ignore(
    gate(
      r,
      checks,
      "changed-allowance",
      source,
      choice,
      ["--strategy", "--allow-interruption", unit, "--accept", id],
      3,
      cli,
    ),
  )
  ignore(
    gate(
      r,
      checks,
      "unexpected-strict-selection",
      source,
      dest,
      ["--accept", id],
      3,
      cli,
    ),
  )
  let other = sample + "same-plan.json"
  write_bytes(other, encode(text(load_bytes(pause)) + "\n"))
  let swapped = r.pack_plan(other, "also-clear")
  let independent = r.root + "/also-clear.json"
  ignore(r.command(["gate", "--bundle", swapped, "--report", independent], 0))
  ignore(gate(r, checks, "changed-clear-zip", source, swapped, confirm, 3, cli))
  let changed = r.root + "/changed.cjs"
  write_bytes(changed, encode(text(load_bytes(cli)) + "\n"))
  ignore(gate(r, checks, "changed-tool", source, choice, confirm, 3, changed))
  expect(checks.length() == 31, "Repair checks missing")
  if evidence is Some(base) {
    for
      (name, code) in [
        ("automatic-recheck", 0),
        ("review-only", 2),
        ("confirmed", 0),
        ("changed-clear-zip", 3),
        ("comparison-is-not-a-receipt", 3),
      ] {
      let folder = base + "/" + name + "/"
      for
        file in [
          "comparison.json", "selection.json", "receipt.json", "would-deploy.json",
        ] {
        let origin = r.root + "/" + name + "/" + file
        if exists(origin) {
          copy_file(origin, folder + file)
        }
      }
      if name == "comparison-is-not-a-receipt" {
        copy_file(comparison, folder + "rejected.json")
      }
      if name == "changed-clear-zip" {
        copy_file(independent, folder + "independent-pass.json")
      }
      let allowed = exists(folder + "would-deploy.json")
      expect(
        allowed == (code == 0) && checks[name] == @json.to_json(code),
        name + " observation",
      )
      write_json(folder + "outcome.json", {
        "case": name,
        "exit_code": code,
        "archive_sha256": r.digest,
        "would_deploy": allowed,
        "fixture_rehearsal": true,
      })
    }
  }
  println("31 repair checks passed")
  {
    "archive_sha256": r.digest,
    "cli_sha256": hash(load_bytes(cli)),
    "checks": Json::object(checks),
  }
}

///|
fn gate(
  r : Release,
  checks : Map[String, Json],
  name : String,
  input : String,
  output : String,
  flags : Array[String],
  code : Int32,
  cli : String,
) -> String raise {
  let unit = "next.socket"
  let dir = r.root + "/" + name
  let args = [
    "repair-gate", "--original", input, "--proposed", output, "--unit", unit, "--cli",
    cli, "--out", dir,
  ]
  args.append(flags)
  ignore(r.command(args, code, tool=cli))
  checks[name] = @json.to_json(code)
  for file in ["would-deploy.json", "receipt.json"] {
    expect(exists(dir + "/" + file) == (code == 0), name + " " + file)
  }
  if code == 0 {
    let proof = read_json(dir + "/comparison.json")
    for file in ["would-deploy.json", "receipt.json"] {
      let record = read_json(dir + "/" + file)
      expect(
        key(record, "bundle_sha256") == hash(load_bytes(output)) &&
        att(record, "bundle_sha256") == att(proof, "proposed_sha256") &&
        key(record, "cli_sha256") == hash(load_bytes(cli)) &&
        att(record, "cli_sha256") == att(proof, "tool_sha256"),
        name + " digest",
      )
    }
  }
  dir
}

///|
/// A later recreation cannot clear a gap while the retained unit still had
/// the temporary port. Changing the required policy is a separate difference.
fn verify_constraints(
  source : Bytes,
  fixed : Bytes,
  alternate : Bytes,
) -> Unit raise {
  guard @bundle.read(source) is Ok(start) &&
    @bundle.read(fixed) is Ok(finish) &&
    @bundle.read(alternate) is Ok(pause) else {
    fail("Invalid example plans")
  }
  let unit = "next.socket"
  let strict = { ..start.plan, require_clear: true, }
  let weaker = @preflight.compare_repairs(strict, finish.plan, unit)
  expect(
    weaker.exit_code != 0 && !weaker.differences.is_empty(),
    "Weakened repair policy",
  )
  let strategy = @preflight.compare_strategy(strict, pause.plan, unit, [
    "legacy.socket", unit,
  ])
  expect(
    strategy.status != "review_required" && !strategy.differences.is_empty(),
    "Weakened strategy policy",
  )
  let steps = finish.plan.checkpoints.copy()
  steps.push({ name: "early-cutover", stage: finish.plan.candidate, })
  let delayed = { ..finish.plan, checkpoints: steps, }
  guard @preflight.trace_rebinds(delayed) is Ok([_, middle, last]) &&
    middle.pending.length() == 1 &&
    middle.pending[0].since == "early-cutover" &&
    last.pending.is_empty() else {
    fail("Lost the earliest unverified stage")
  }
}
