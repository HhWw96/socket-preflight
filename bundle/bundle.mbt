///|
/// An immutable ZIP byte snapshot is parsed without extracting any files.
/// The original rollout schema determines which report shape is returned.
pub(all) struct CheckedBundle {
  plan : @preflight.DeploymentPlan
  report : Json
  exit_code : Int32
}

///|
/// Return a plan with selected fragments and source lines, even if it conflicts.
/// Malformed ZIPs, invalid stage roots and invalid directives in the plan are errors.
/// Check exit_code for conflicts (1) or incomplete coverage (2) before deployment.
pub fn read(data : Bytes) -> Result[CheckedBundle, String] {
  let loaded = @deployment.unpack(data) catch {
    error => return Err(error.to_string())
  }
  let (report, exit_code) = match loaded {
    @deployment.Legacy(input) => {
      let r = @preflight.analyze_rollout(input)
      (@json.to_json(r), r.exit_code)
    }
    @deployment.Staged(first, steps, last, clear, rebinds) => {
      let r = @preflight.analyze_staged_rollout_with_rebinds(
        first,
        steps,
        last,
        rebinds,
        require_clear=clear,
      )
      (@json.to_json(r), r.exit_code)
    }
  }
  if exit_code == 3 {
    return Err(report.stringify())
  }
  Ok({ plan: @deployment.plan(loaded), report, exit_code, })
}

///|
fn pair(
  original : Bytes,
  proposed : Bytes,
) -> Result[(@preflight.DeploymentPlan, @preflight.DeploymentPlan), String] {
  let left = @deployment.unpack(original) catch {
    e => return Err("original: " + e.to_string())
  }
  let right = @deployment.unpack(proposed) catch {
    e => return Err("proposed: " + e.to_string())
  }
  Ok((@deployment.plan(left), @deployment.plan(right)))
}

///|
/// Compare two deployment ZIPs with the same required stages and target.
/// A verified report is not a delivery receipt.
pub fn compare_repairs(
  original : Bytes,
  proposed : Bytes,
  unit : String,
) -> Result[@preflight.RepairReport, String] {
  match pair(original, proposed) {
    Ok((left, right)) => Ok(@preflight.compare_repairs(left, right, unit))
    Err(e) => Err(e)
  }
}

///|
/// Evaluate a different stage order or coexistence set. The permitted unit
/// names describe an interruption budget. This function never grants approval.
pub fn compare_strategy(
  original : Bytes,
  proposed : Bytes,
  unit : String,
  permitted : Array[String],
) -> Result[@preflight.StrategyReport, String] {
  match pair(original, proposed) {
    Ok((left, right)) =>
      Ok(@preflight.compare_strategy(left, right, unit, permitted))
    Err(e) => Err(e)
  }
}
