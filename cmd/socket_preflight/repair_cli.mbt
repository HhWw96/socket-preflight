///|
fn load_deployment(file : String) -> Result[@preflight.DeploymentPlan, String] {
  read_rollout(file, Map([])).map(@deployment.plan)
}

///|
fn run_repair(args : ArrayView[String]) -> Unit {
  let (params, allowances) : (ArrayView[String], Array[String]?) = match args {
    [.. rest, "--strategy", "--allow-interruption", names, "--json"] =>
      (rest, Some(names.split(",").map(s => s.to_owned()).collect()))
    [.. rest, "--strategy", "--json"] => (rest, Some([]))
    [.. rest, "--json"] => (rest, None)
    _ => (args, None)
  }
  guard args.last() == Some("--json") &&
    params is ["--original", old, "--proposed", next, "--unit", unit] else {
    emit_comparison(
      @preflight.comparison_error(
        "Expected repair --original PLAN --proposed PLAN --unit NAME --json",
      ),
      true,
    )
    return
  }
  match (load_deployment(old), load_deployment(next)) {
    (Ok(original), Ok(proposed)) => {
      if allowances is Some(names) {
        let review = @preflight.compare_strategy(
          original, proposed, unit, names,
        )
        println(@json.to_json(review).stringify())
        exit_status(review.exit_code)
        return
      }
      let result = @preflight.compare_repairs(original, proposed, unit)
      println(@json.to_json(result).stringify())
      exit_status(result.exit_code)
    }
    (Err(message), _) | (_, Err(message)) =>
      emit_comparison(@preflight.comparison_error(message), true)
  }
}
