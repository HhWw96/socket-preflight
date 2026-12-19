///|
extern "js" fn split_plan_path(file : String) -> FixedArray[String] =
  #| file => {
  #|   const path = process.getBuiltinModule("node:path");
  #|   const absolute = path.resolve(file);
  #|   return [path.dirname(absolute), path.basename(absolute)];
  #| }

///|
extern "js" fn stage_root_reference(
  directory : String,
  root : String,
) -> FixedArray[String] =
  #| (directory, root) => {
  #|   const path = process.getBuiltinModule("node:path");
  #|   if (path.parse(root).root && !path.isAbsolute(root)) return ["", "", ""];
  #|   const resolved = path.resolve(directory, root);
  #|   if (path.isAbsolute(root)) {
  #|     if (resolved === directory) return [directory, "", resolved];
  #|     const prefix = directory.endsWith(path.sep) ? directory : directory + path.sep;
  #|     const anchor = resolved.startsWith(prefix) ? directory : path.parse(resolved).root;
  #|     const parts = resolved.slice(anchor.length).split(path.sep).filter(Boolean);
  #|     return [anchor, parts.join("/"), resolved];
  #|   }
  #|   let anchor = directory;
  #|   const parts = path.normalize(root).split(path.sep).filter(part => part && part !== ".");
  #|   while (parts[0] === "..") { anchor = path.dirname(anchor); parts.shift(); }
  #|   return [anchor, parts.join("/"), resolved];
  #| }

///|
fn read_rollout(
  file : String,
  roots : Map[String, String],
) -> Result[@deployment.LoadedRollout, String] {
  let location = split_plan_path(file)
  let directory = location[0]
  let content = probe(open_probe(directory), location[1], "read")
  if content[0] != "read" {
    return Err("Cannot read rollout plan (\{content[0]}).")
  }
  @deployment.decode_plan(content[1], fn(label, root) {
    let reference = stage_root_reference(directory, root)
    if reference[0].is_empty() {
      return Err("\{label}: Ambiguous stage root.")
    }
    let kind = probe(open_probe(reference[0]), reference[1], "kind")[0]
    if kind != "directory" {
      return Err(
        "\{label}: Stage root must match an existing directory exactly (\{kind}).",
      )
    }
    let resolved = reference[2]
    roots[label] = resolved
    let reader = open_probe(resolved)
    Ok((path, op) => probe(reader, path, op))
  })
}

///|
fn show_rollout_stage(label : String, stage : @preflight.Comparison) -> Unit {
  println("[\{label}]")
  show_comparison(stage)
  if stage.candidate is Some(current) {
    show_issues(current, label + " ")
  }
}

///|
fn emit_checkpoint_rollout(
  report : @preflight.CheckpointRolloutReport,
  json : Bool,
) -> Unit {
  if json {
    println(@json.to_json(report).stringify(indent=2))
  } else {
    println("ROLLOUT \{report.status.to_upper()}")
    for checkpoint in report.checkpoints {
      show_rollout_stage(checkpoint.name, checkpoint.result)
    }
    if report.candidate is Some(candidate) {
      show_rollout_stage("candidate", candidate)
      if candidate.baseline is Some(baseline) {
        show_issues(baseline, "baseline ")
      }
    }
    report.issues.each(issue => show_issue("rollout", issue))
  }
  exit_status(report.exit_code)
}

///|
fn run_rollout(args : ArrayView[String]) -> Unit {
  let json = args.any(arg => arg == "--json")
  let sarif = args.any(arg => arg == "--sarif")
  let options = []
  for argument in args {
    if argument != "--json" && argument != "--sarif" {
      options.push(argument)
    }
  }
  let roots : Map[String, String] = Map([])
  let required_args = if json || sarif { 3 } else { 2 }
  let input = if !(json && sarif) &&
    args.length() == required_args &&
    options.length() == 2 &&
    options[0] == "--plan" &&
    !options[1].is_empty() &&
    !options[1].has_prefix("--") {
    read_rollout(options[1], roots)
  } else {
    Err("Supply --plan <plan.json> and optionally one of --json or --sarif.")
  }
  let report = match input {
    Ok(@deployment.Legacy(plan)) => @preflight.analyze_rollout(plan)
    Ok(
      @deployment.Staged(
        baseline,
        stages,
        candidate,
        require_clear,
        rebind_units,
      ),
    ) => {
      let result = @preflight.analyze_staged_rollout_with_rebinds(
        baseline,
        stages,
        candidate,
        rebind_units,
        require_clear~,
      )
      if sarif {
        let stages = result.checkpoints.map(checkpoint => {
          (checkpoint.name, Some(checkpoint.result))
        })
        stages.push(("candidate", result.candidate))
        emit_rollout_sarif(
          stages,
          roots,
          result.issues,
          result.exit_code,
          require_clear~,
        )
      } else {
        emit_checkpoint_rollout(result, json)
      }
      return
    }
    Err(message) => @preflight.rollout_error(message)
  }
  if sarif {
    emit_rollout_sarif(
      [("transition", report.transition), ("candidate", report.candidate)],
      roots,
      report.issues,
      report.exit_code,
    )
    return
  }
  if json {
    println(@json.to_json(report).stringify(indent=2))
  } else {
    println("ROLLOUT \{report.status.to_upper()}")
    for
      (label, result) in [
        ("transition", report.transition),
        ("candidate", report.candidate),
      ] {
      if result is Some(stage) {
        show_rollout_stage(label, stage)
      }
    }
    if report.candidate is Some(result) && result.baseline is Some(baseline) {
      show_issues(baseline, "baseline ")
    }
    report.issues.each(issue => show_issue("rollout", issue))
  }
  exit_status(report.exit_code)
}
