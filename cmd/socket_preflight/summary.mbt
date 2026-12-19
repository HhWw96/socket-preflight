///|
fn show_problems(lines : Array[String], obj : Json) -> Unit {
  for issue in items(attr(obj, "issues"))[:].iter().take(5) {
    let code = field(issue, "code")
    let msg = field(issue, "message")
    lines.push("  [\{code}] \{msg}")
  }
}

///|
fn summary_stage(lines : Array[String], label : String, stage : Json) -> Unit {
  if stage is Null {
    return
  }
  lines.push("\n" + label + " — " + field(stage, "status"))
  let scan = attr(stage, "candidate")
  if scan is Object(_) {
    let total = field(scan, "conflict_count")
    let n = items(attr(stage, "new_conflicts")).length()
    let old = items(attr(stage, "existing_conflicts")).length()
    let missing = items(attr(stage, "uncertain_new")).length()
    lines.push(
      "  Active pairs: \{total} total, \{n} new, \{old} existing, \{missing} uncertain",
    )
    if attr(scan, "conflicts_omitted") is Number(count, ..) && count > 0 {
      lines.push(
        "  " +
        field(scan, "conflicts_omitted") +
        " conflict pairs omitted by the CLI",
      )
    }
  }
  for group in ["new", "existing"] {
    for conflict in items(attr(stage, group + "_conflicts")).iter().take(5) {
      lines.push("  " + group + " conflict on TCP " + field(conflict, "port"))
      for side in ["first", "second"] {
        let listener = attr(conflict, side)
        let source = attr(attr(listener, "setting"), "source")
        lines.push(
          "    " +
          field(listener, "unit") +
          " at " +
          field(source, "path") +
          ":" +
          field(source, "line"),
        )
      }
    }
  }
  for obj in [stage, scan, attr(stage, "baseline")] {
    show_problems(lines, obj)
    for unit in items(attr(obj, "units")) {
      show_problems(lines, unit)
    }
  }
  let base = attr(stage, "baseline")
  if attr(base, "conflicts_omitted") is Number(count, ..) && count > 0 {
    lines.push(
      "  Baseline: " +
      field(base, "conflicts_omitted") +
      " pairs omitted, absence cannot be established",
    )
  }
}

///|
fn summarize(receipt : Json) -> Unit raise {
  let code = field(receipt, "exit_code")
  let status = match code {
    "0" => "Passed"
    "1" => "Conflicts blocked"
    "2" => "Coverage incomplete"
    "3" => "Input error"
    _ => fail("Invalid receipt")
  }
  let lines = [
    "Deployment ZIP SHA-256  " + field(receipt, "bundle_sha256"),
    "CLI SHA-256             " + field(receipt, "cli_sha256"),
  ]
  let rollout = attr(receipt, "rollout")
  if rollout is Object(_) {
    lines.push("Tool version            " + field(rollout, "version"))
    lines.push(
      "Coverage                " +
      (if attr(rollout, "complete") == true {
        "complete"
      } else {
        "incomplete"
      }),
    )
    show_problems(lines, rollout)
    summary_stage(lines, "transition", attr(rollout, "transition"))
    for point in items(attr(rollout, "checkpoints")) {
      summary_stage(lines, field(point, "name"), attr(point, "result"))
    }
    summary_stage(lines, "candidate", attr(rollout, "candidate"))
  } else {
    lines.push(field(receipt, "error"))
  }
  let text = lines
    .join("\n")
    .replace_all(old="&", new="&amp;")
    .replace_all(old="<", new="&lt;")
    .replace_all(old=">", new="&gt;")
  println(
    "## SocketPreflight deployment gate\n\n**\{status}** · exit code `\{code}`\n\n<pre>\n\{text}\n</pre>\n\nSee `receipt.json`.",
  )
}
